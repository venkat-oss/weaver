#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Offline differential: authentic Forge template and resolver source."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

proof = Path(__file__).resolve().parent
repo = proof.parent
stock = Path(shutil.which(os.environ.get("WEAVER", "weaver"))).resolve(strict=True)
cue = Path(shutil.which(os.environ.get("CUE", "cue"))).resolve(strict=True)
assert sys.argv[1:] in ([], ["--source-only"]), sys.argv
candidate = None
if not sys.argv[1:]:
    candidate = Path(shutil.which(os.environ["WEAVER_CLI"])).resolve(strict=True)
    assert not candidate.samefile(stock), "use a freshly built candidate"
templates = repo / "crates/weaver_forge/templates/entity_lookup"
fixture = repo / "crates/weaver_resolver/data/entity-assoc-imports/local_shapes/registry"
pins = {
    templates / "entity_identity.j2": "ae888fd001b4c42bd351916d13c3fa46b8e0846a6532c404351a96807e61b79c",
    templates / "weaver.yaml": "17b07094092a34512bea042424463a978bac1257060f6a6de53ef50acd512451",
    fixture / "manifest.yaml": "030ff47d5077ace0b35a40edf749fe8ac126a741200604753b168842b9afa41c",
    fixture / "registry.yaml": "6230bc73d5388eebd1ded98497242458574f9088ae8ec1df5c0fa4df54f882ae",
    stock: "480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba",
    cue: "b1e73b13d87ed1812de7626108324600f478b9b862bc926f9a360ffd01d19297",
}
for path, digest in pins.items():
    with path.open("rb") as handle:
        assert hashlib.file_digest(handle, "sha256").hexdigest() == digest, path

raw = (fixture / "registry.yaml").read_text()
start = raw.index("    entity_associations:", raw.index("\nspans:"))
pattern = raw[start:]
nested = """    entity_associations:
      - all_of:
          - service
          - one_of:
              - host.windows
              - host
"""
with tempfile.TemporaryDirectory(prefix="weaver-entity-generation-") as folder:
    work = Path(folder)
    target = work / "templates/entity_lookup"
    shutil.copytree(templates, target)
    config = work / "empty.toml"
    config.touch()
    home = work / "home"
    home.mkdir()
    publication = work / "publication.cue"
    publication.write_text('package registry\npublication: schema_url: "https://example.com/local-shapes/1.0.0"\n')
    env = {**os.environ, "PATH": str(cue.parent) + os.pathsep + os.environ["PATH"], "CUE_REGISTRY": "none", "CUE_CACHE_DIR": str(work / "cue-cache"),
           "HOME": str(home), "XDG_CONFIG_HOME": str(home), "GOMAXPROCS": "2", "GOMEMLIMIT": "400MiB", "TERM": "dumb", "NO_COLOR": "1"}

    def run(argv):
        return subprocess.run(argv, cwd=work, env=env, timeout=20, capture_output=True)

    def pair(label, source, manifest=None):
        directory = work / label
        directory.mkdir()
        if manifest is None:
            shutil.copyfile(fixture / "manifest.yaml", directory / "manifest.yaml")
        else:
            (directory / "manifest.yaml").write_text(manifest)
        model = directory / "registry.yaml"
        model.write_text(source)
        out = work / (label + "-stock")
        old = run([stock, "--quiet", "registry", "generate", "entity_lookup",
                   out, "--templates", target.parent, "--v2", "--skip-policies", "-r", directory])
        exported = run([cue, "export", proof / "registry.cue", proof / "import-v2.cue",
                        publication, model, "-l", "source:", "-e", "registry"])
        assert exported.returncode == 0, exported
        authored = directory / "source.cue"
        authored.write_bytes(b"package registry\nregistry: " + exported.stdout)
        inputs = [proof / "registry.cue", proof / "materialized.cue",
                  proof / "local-entity-identity.cue", publication, authored]
        checked = run([cue, "vet", "-c", *inputs])
        projected = run([cue, "export", *inputs, "-e", "localEntityIdentity.text"])
        return old, out, authored, checked, projected

    def adapter(src, destination, *extra, options=("--v2", "--skip-policies")):
        return run([candidate, "--quiet", "registry", "generate", "cue-local-entity-identity",
                    destination, *options, "--cue-file", publication, "--cue-file", src, *extra])

    def refuse(src, *extra, options=("--v2", "--skip-policies")):
        if candidate:
            out = work / "refusal"
            bad = adapter(src, out, *extra, options=options)
            assert bad.returncode != 0 and not bad.stdout and not out.exists(), bad

    for name, value in (("unchanged", raw), ("nested", raw[:start] + nested),
                        ("no-assoc", raw[:start])):
        old, out, authored, checked, new = pair(name, value)
        assert checked.returncode == 0, checked
        report = json.loads(new.stdout).encode() if new.returncode == 0 else None
        assert old.returncode == new.returncode == 0, (old.stderr, new.stderr)
        assert not new.stderr and not old.stdout
        assert [x.name for x in out.iterdir()] == ["entity_identity.txt"]
        assert report == (out / "entity_identity.txt").read_bytes(), (old, new)
        if candidate:
            actual_out = work / (name + "-candidate")
            actual = adapter(authored, actual_out)
            assert actual.returncode == 0 and not actual.stdout, actual
            assert [x.name for x in actual_out.iterdir()] == ["entity_identity.txt"]
            artifact = actual_out / "entity_identity.txt"
            fingerprint = (artifact.stat().st_ino, artifact.stat().st_mtime_ns, artifact.read_bytes())
            assert fingerprint[2] == report
            occupied = adapter(authored, actual_out)
            assert occupied.returncode != 0 and not occupied.stdout, occupied
            assert [x.name for x in actual_out.iterdir()] == ["entity_identity.txt"]
            assert (artifact.stat().st_ino, artifact.stat().st_mtime_ns, artifact.read_bytes()) == fingerprint
        refuse(authored, "--templates", str(target.parent))
        refuse(authored, options=("--v2",))
        refuse(authored, options=("--skip-policies",))
        if name == "nested":
            assert b"  all_of:\n" in report and b"    one_of:\n" in report
            assert report.count(b"identity: host.id") == 2, new.stdout
        print(name, len(report), hashlib.sha256(report).hexdigest())

    old, out, authored, checked, new = pair("unknown", raw.replace(pattern, pattern.replace("- host", "- absent.entity")))
    assert old.returncode != 0 and not out.exists(), old
    assert checked.returncode != 0 and not checked.stdout, checked
    assert new.returncode != 0 and not new.stdout and new.stderr, new
    refuse(authored)

    extra = raw + raw[raw.index("\nspans:")+len("\nspans:"):].replace("shapes.request", "shapes.second", 1)
    old, out, authored, checked, new = pair("multiple", extra)
    assert old.returncode == 0 and out.exists(), old
    assert checked.returncode != 0 and not checked.stdout, checked
    assert new.returncode != 0 and not new.stdout and b"exactly one base span" in new.stderr, new
    refuse(authored)

    external = "file_format: definition/2" + raw[raw.index("\nspans:"):start] + "    entity_associations:\n      - host\n"
    external_manifest = (fixture / "manifest.yaml").read_text() + (
        "dependencies:\n  - schema_url: https://example.com/base/1.0.0\n    registry_path: " +
        str(fixture.parent.parent / "base") + "\n")
    old, out, authored, checked, new = pair("external", external, external_manifest)
    assert old.returncode == 0 and b"defined in: https://example.com/base/1.0.0" in (
        out / "entity_identity.txt").read_bytes(), old
    assert checked.returncode != 0 and not checked.stdout, checked
    assert new.returncode != 0 and not new.stdout and new.stderr, new
    refuse(authored)

    configured_out = work / "configured-stock"
    configured = run([stock, "--quiet", "--config", config, "registry", "generate", "entity_lookup",
                      configured_out, "--templates", target.parent, "--v2", "--skip-policies",
                      "-r", fixture])
    assert configured.returncode == 0 and not configured.stdout and not configured_out.exists(), configured

    if candidate:
        authored = work / "unchanged/source.cue"
        absent = work / "compatibility-candidate-must-not-exist"
        inputs = ["--v2", "--skip-policies", "--cue-file", publication, "--cue-file", authored]
        alias = run([candidate, "--quiet", "registry", "generate", "entity_lookup", absent, *inputs])
        assert alias.returncode != 0 and not alias.stdout and not absent.exists(), alias
        with_config = run([candidate, "--quiet", "--config", config, "registry", "generate",
                           "cue-local-entity-identity", absent, *inputs])
        assert with_config.returncode != 0 and not with_config.stdout and not absent.exists(), with_config

print("Exact report bytes; stock-only multiple-span, externally owned entity, and empty-global-config cases remain outside admission.")

if candidate:
    print("Built explicit CUE report: exact stock bytes, no legacy target alias, and effect-free refusals.")
else:
    print("Closed authored CUE snapshots: full vet and exact stock bytes. Candidate not run.")
