#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
: "${WEAVER_SEMCONV_V140:?set the pinned SemConv fixture checkout}"
exec python3 - <<'PY'
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile

here = Path.cwd() / "cue-native"
cue = os.environ.get("CUE", "cue")
stock = os.environ.get("WEAVER", "weaver")
semconv = os.environ["WEAVER_SEMCONV_V140"]
pin = "7fe537301d17919af7d7eb65b32e9be35da2c497"
assert subprocess.check_output([stock, "--version"]) == b"weaver 0.29.0\n"
assert subprocess.check_output([cue, "version"]).splitlines()[0] == b"cue version v0.17.1"

def digest(data):
    return hashlib.sha256(data).hexdigest()

def pin_read(path):
    return subprocess.check_output(["git", "-C", semconv, "show", f"{pin}:model/otel/{path}"])

source = pin_read("deprecated/entities-deprecated.yaml")
assert digest(source) == "761fbfb4dac728d61388f37baf116631aeccc899abe40ccf8b0a6755204775ef"
original = pin_read("registry.yaml")
assert digest(original) == "b6be8f4b4c0a139d3754303ec504cc24b3aafc1b9c918222134eacefcf553a5f"
group = re.search(rb"(?ms)^  - id: registry\.otel\.scope\n.*?(?=^  - id: |\Z)", original)[0]
header, definitions = group.split(b"      - id: otel.scope.name", 1)
attrs = b"groups:\n" + header + b"      - id: otel.scope.name" + definitions.partition(
    b"      - id: otel.scope.schema_url")[0]
assert digest(attrs) == "88dfa62d06df3660b5ab1cc184cd744d15739383fb9101f70c9734a229d09942"

with tempfile.TemporaryDirectory() as path:
    work = Path(path)
    config = work / "empty.toml"
    config.touch()
    pub = work / "publication.cue"
    pub.write_text('package registry\npublication: {schema_url: "https://example.test/otel/1.0.0", stability: "development"}\n')
    env = {**os.environ, "CUE": cue, "GOMAXPROCS": "2", "NO_COLOR": "1"}
    stamp = b"      reason: obsoleted\n"
    assert source.count(stamp) == 1

    def run(*args, ok=True):
        p = subprocess.run(args, cwd=work, env=env, capture_output=True, timeout=25)
        assert (p.returncode == 0) == ok, p
        return p

    def yaml(path, expr=None):
        args = ["-e", expr] if expr is not None else []
        return json.loads(run(cue, "export", path, *args).stdout)

    base = [stock, "--quiet", "--config", config, "registry"]
    for fixture, written, expected in (
        ("original", None, "Obsoleted."),
        ("explicit", "Deliberate legacy note.", "Deliberate legacy note."),
        ("empty", "", ""),
    ):
        model = work / fixture
        model.mkdir()
        src = model / "entity.yaml"
        src.write_bytes(source if written is None else source.replace(
            stamp, stamp + f"      note: {json.dumps(written)}\n".encode()))
        definitions = model / "attrs.yaml"
        definitions.write_bytes(attrs)
        (model / "manifest.yaml").write_text("file_format: definition_manifest/2.0\n"
                                             "schema_url: https://example.test/otel/1.0.0\n"
                                             "stability: development\n")
        v1 = json.loads(run(*base, "resolve", "-r", model, "--v2=false", "--skip-policies",
                            "-f", "json").stdout)
        legacy = next(g for g in v1["groups"] if g["id"] == "entity.otel.scope")
        expected_dep = {"reason": "obsoleted", "note": expected}
        assert legacy["deprecated"] == expected_dep
        assert [row["name"] for row in legacy["attributes"]] == ["otel.scope.name", "otel.scope.version"]
        native = work / f"{fixture}.cue"
        native.write_bytes(run(here/"import-mixed.sh", "--with-sources", src, definitions).stdout)
        authored, attr_source = yaml(native, "mixedInputSources")
        assert authored == {"path": str(src), "definition": yaml(src)}
        assert attr_source == {"path": str(definitions), "definition": yaml(definitions)}
        authored_dep = authored["definition"]["groups"][0]["deprecated"]
        assert ("note" in authored_dep) == (written is not None)
        if written is not None:
            assert authored_dep["note"] == written
        warning, = yaml(native, "mixedImportDiagnostics")
        assert warning == {"code": "EntityConvertedToAttributeGroup", "group_id": "entity.otel.scope",
                           "source_path": str(src)}
        stock_wire, native_wire = work / f"{fixture}-stock", work / f"{fixture}-native"
        run(*base, "package", "-r", model, "--v2", "--skip-policies", "--resolved-registry-uri",
            "resolved.yaml", "-o", stock_wire)
        run(here/"package.sh", native_wire, native, pub)
        for name in ("manifest.yaml", "resolved.yaml"):
            assert yaml(stock_wire/name) == yaml(native_wire/name), (fixture, name)
        decoded = json.loads(run(*base, "resolve", "-r", native_wire, "--v2", "--skip-policies",
                                 "-f", "json").stdout)
        public, = decoded["registry"]["attribute_groups"]
        assert public["id"] == "entity.otel.scope" and public["deprecated"] == expected_dep
        assert decoded["registry"]["entities"] == []
    original_model = work/"original"
    dest = original_model/"entity.yaml"
    defs = original_model/"attrs.yaml"
    refused = run(here/"import-mixed.sh", dest, defs, ok=False)
    assert not refused.stdout and b"V1 entity deprecation demotion requires retained authored sources" in refused.stderr, refused
    negative = work / "refused.yaml"
    negative.write_bytes(source.replace(
        b"      - ref: otel.scope.name\n        requirement_level: recommended\n",
        b"      - ref: otel.scope.name\n        role: identifying\n        requirement_level: required\n",
    ))
    refused = run(here/"import-mixed.sh", "--with-sources", negative, defs, ok=False)
    assert not refused.stdout and b"only for roleless entity demotion" in refused.stderr, refused
    negative.write_bytes(source.replace(stamp, b"      reason: uncategorized\n"))
    refused = run(here/"import-mixed.sh", "--with-sources", negative, defs, ok=False)
    assert not refused.stdout and b"deprecated" in refused.stderr, refused
    # The explicit wire-only local-directory route cannot discard the
    # original entity declaration by silently relying on its sidecar.
    inputs, paths = [], {}
    for i, src in enumerate((dest, defs)):
        ordinal = f"{i:06d}"
        decoded = work / f"{ordinal}.cue"
        run(cue, "import", "-p", "registry", "--list", "-l", "_legacyDirectoryDocuments:",
            "-l", json.dumps(ordinal), "yaml:", src, "-o", decoded)
        paths[ordinal] = str(src)
        inputs.append(decoded)
    context = work / "wire-only.cue"
    context.write_text("package registry\n"
                       f"_legacyDirectoryPaths: {json.dumps(paths)}\n"
                       "_mixedDirectoryWireOnlyPublication: true\n")
    refused = run(cue, "export", here/"registry.cue", here/"import-mixed.cue",
                  here/"directory-legacy-stage.cue", *inputs, context, "-e", "localLegacyStage", ok=False)
    assert not refused.stdout and b"V1 entity deprecation demotion requires retained authored sources" in refused.stderr, refused
    assert dest.read_bytes() == source and defs.read_bytes() == attrs
print("Pinned OTel scope demotion: authored deprecation retained, stock V1 and V2 exact, stock re-read passed.")
PY
