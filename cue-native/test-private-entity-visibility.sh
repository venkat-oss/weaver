#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
exec python3 - <<'PY'
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

repo = Path.cwd()
fixtures = repo / "crates/weaver_resolver/data/entity-assoc-imports"
module = repo / "cue-native"
stock = Path(shutil.which(os.getenv("WEAVER", "weaver"))).resolve(strict=True)
cue = Path(shutil.which(os.getenv("CUE", "cue"))).resolve(strict=True)
assert hashlib.sha256(stock.read_bytes()).hexdigest() == "480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba"
with tempfile.TemporaryDirectory(prefix="weaver-private-entity-") as tmp:
    tmp = Path(tmp)
    env = {**os.environ, "CUE_REGISTRY": "none", "CUE_CACHE_DIR": str(tmp / "cache")}
    def run(bin_, *args, check=True):
        r = subprocess.run([bin_, *args], cwd=tmp, env=env, capture_output=True, timeout=25)
        if check:
            assert r.returncode == 0, (r.args, r.stderr)
        return r

    def data(path):
        return json.loads(run(cue, "export", path).stdout)

    def stock_package(source, out, check=True):
        return run(stock, "--quiet", "registry", "package", "--v2", "--skip-policies",
                   "-r", source, "--resolved-registry-uri", "resolved.yaml", "-o", out, check=check)

    def model(source, label):
        out = tmp / (label + ".json")
        out.write_bytes(run(cue, "export", module / "registry.cue", module / "import-v2.cue",
                            source / "registry.yaml", "-l", "source:", "-e", "registry").stdout)
        authored = tmp / (label + "-authored.cue")
        run(cue, "import", "-p", "registry", "-l", "registry:", out, "-o", authored)
        manifest = data(source / "manifest.yaml")
        metadata = {k: manifest[k] for k in ("schema_url", "description") if k in manifest}
        metadata["stability"] = manifest.get("stability", "development")
        publish = tmp / (label + "-publication.cue")
        publish.write_text("package registry\npublication: " + json.dumps(metadata) + "\n")
        return authored, publish

    def wires(out):
        assert set(p.name for p in out.iterdir()) == {"manifest.yaml", "resolved.yaml"}
        return {p.name: data(p) for p in out.iterdir()}

    rival = tmp / "rival"
    stock_package(fixtures / "rival_base", rival)
    rival_url = data(rival / "manifest.yaml")["schema_url"]

    def consumer(tag, inputs):
        source = tmp / (tag + "-source")
        source.mkdir()
        manifest = {"file_format": "definition_manifest/2.0",
                    "schema_url": "https://consumer.example/path/1.0.0",
                    "dependencies": [{"schema_url": data(p / "manifest.yaml")["schema_url"],
                                      "registry_path": str(p)} for p in inputs]}
        (source / "manifest.yaml").write_text(json.dumps(manifest))
        (source / "registry.yaml").write_text("""
file_format: definition/2
metrics:
  - name: consumer.count
    brief: External host association.
    instrument: counter
    unit: "{request}"
    stability: stable
    entity_associations: [host]
""")
        return source

    def stats(raw):
        result = json.loads(raw)
        for group, field in (("metrics", "metric_names"), ("events", "event_names"),
                             ("entities", "entity_types")):
            result["registry"][group][field].sort()
        return result

    native_cli = None
    if executable := env.get("WEAVER_CLI"):
        native_cli = Path(shutil.which(executable)).resolve(strict=True)

    def cli_package(author, publish, out, check=True):
        return run(native_cli, "--quiet", "registry", "package", "--v2", "--skip-policies",
                   "--cue-file", author, "--cue-file", publish,
                   "--resolved-registry-uri", "resolved.yaml", "-o", out, check=check)

    for name, source in (
        ("base", fixtures / "base_excluded"),
        ("pair", fixtures / "local_private_pair/registry"),
    ):
        old = tmp / (name + "-old")
        new = tmp / (name + "-new")
        stock_package(source, old)
        author, publication = model(source, name)
        canonical = json.loads(run(cue, "export", module / "registry.cue", author,
                                   "-e", "resolvedRegistry").stdout)
        host = canonical["entities"]["host"]
        assert host["annotations"] == {"dependency_resolution": {"exclude": True}}
        assert [r["key"] for r in host["identity"]] == ["host.id"]
        run(module / "package.sh", new, author, publication)
        actual = wires(new)
        assert actual == wires(old), (actual, wires(old))
        if native_cli is not None:
            out = tmp / (name + "-cli")
            cli_package(author, publication, out)
            assert wires(out) == actual
        stock_stats = run(stock, "--quiet", "registry", "stats", "--v2", "-r", source, "--format", "json")
        native_stats = run(cue, "export", module / "registry.cue", module / "stats.cue",
                           author, "-e", "statsStructured")
        assert stats(native_stats.stdout) == stats(stock_stats.stdout)
        wire = actual["resolved.yaml"]
        ent = wire["registry"]["entities"][0]
        assert ent["type"] == "host" and ent["annotations"] == host["annotations"]
        assert wire["attribute_catalog"][ent["identity"][0]]["key"] == "host.id"
        assert wire["refinements"]["entities"][0]["annotations"] == host["annotations"]
        if name == "pair":
            metric = wire["registry"]["metrics"][0]
            assert metric["annotations"] == host["annotations"]
            assert metric["entity_associations"] == [{"type": "host"}]
        for pack in (old, new):
            tag = pack.name
            denied = tmp / (tag + "-denied")
            no_rival = stock_package(consumer(tag, [pack]), denied, check=False)
            assert no_rival.returncode != 0 and not denied.exists()
            if name == "base":
                for order, providers in (("first", [pack, rival]), ("second", [rival, pack])):
                    user = consumer(tag + "-" + order, providers)
                    out = tmp / (user.name + "-package")
                    stock_package(user, out)
                    payload = data(out / "resolved.yaml")
                    row = payload["registry"]["metrics"][0]["entity_associations"][0]
                    assert row["type"] == "host"
                    assert payload["dependencies"][row["provenance"]["source"]] == rival_url
        # The native association-provider reader's current all-public shape
        # does not represent these packages. It must not emit a weaker owner.
        refused = run(module / "read-association-provider.sh", new, check=False)
        assert refused.returncode != 0 and not refused.stdout and b"visibility" in refused.stderr

    allowed = run(module / "read-association-provider.sh", rival)
    assert rival_url.encode() in allowed.stdout and b"rival.host.uid" in allowed.stdout

    # Same private entity, but the host metric is public: authentic stock
    # counterexample. Both publishers fail before creating the output.
    original_bad = fixtures / "local_private_assoc"
    nested_bad = tmp / "nested-source"
    shutil.copytree(original_bad, nested_bad)
    raw = (nested_bad / "registry.yaml").read_text()
    replaced = raw.replace("      - host", "      - one_of: [host]")
    assert replaced != raw
    (nested_bad / "registry.yaml").write_text(replaced)
    for label, invalid_source in (("direct", original_bad), ("nested", nested_bad)):
        failed_stock = tmp / ("bad-stock-" + label)
        invalid = stock_package(invalid_source, failed_stock, check=False)
        assert invalid.returncode != 0 and not failed_stock.exists()
        authored, publication = model(invalid_source, "bad-" + label)
        failed_native = tmp / ("bad-native-" + label)
        invalid = run(module / "package.sh", failed_native, authored, publication, check=False)
        assert invalid.returncode != 0 and not invalid.stdout and not failed_native.exists()
        assert b"dependency-excluded entity host" in invalid.stderr
        if native_cli is not None:
            denied = tmp / ("bad-cli-" + label)
            invalid = cli_package(authored, publication, denied, check=False)
            assert invalid.returncode == 1 and not invalid.stdout and not denied.exists()
print("Private entity annotations/identity survive stock-equal CUE packages; downstream cannot bind private owners.")
PY
