#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")"
exec python3 - <<'PY'
import copy
import json
import os
from pathlib import Path
import runpy
import subprocess
from tempfile import TemporaryDirectory

module = Path.cwd()
lock = runpy.run_path(str(module / "locked-stock-graph.py"))
stock = lock["executable"](os.environ.get("WEAVER", "weaver"))
cue = lock["executable"](os.environ.get("CUE", "cue"))
assert lock["file_sha"](stock) == lock["STOCK"]
assert subprocess.check_output([cue, "version"], text=True).splitlines()[0] == "cue version v0.17.1"
url = "https://example.test/group-visibility/1.0.0"
manifest = {"file_format": "definition_manifest/2.0", "schema_url": url, "stability": "stable"}
attr = {"key": "lab.id", "brief": "An identifier.", "type": "string", "stability": "stable"}
group = {"id": "lab.group", "attributes": [{"ref": "lab.id", "note": "A bound note."}]}



def canonical_wire(wire):
    # A separate bound note may change physical catalog order; compare
    # all catalog rows and exact typed referents, not their indices.
    catalog = wire["attribute_catalog"]
    wire["attribute_catalog"] = sorted(catalog, key=lambda row: json.dumps(row, sort_keys=True))
    registry = wire["registry"]
    registry["attributes"] = [catalog[i] for i in registry["attributes"]]
    for group in registry["attribute_groups"]:
        for use in group["attributes"]:
            use["definition"] = catalog[use.pop("base")]
    return wire


with TemporaryDirectory(prefix="weaver-v2-tagged-group-") as temp:
    work = Path(temp)
    cfg = work / "weaver.toml"
    cfg.touch()
    options = {"cwd": work, "capture_output": True, "timeout": 20, "env": lock["ENV"]}

    def check(label, declaration, diagnostic=None):
        source = work / label
        source.mkdir()
        (source / "manifest.yaml").write_text(json.dumps(manifest))
        model = source / "model.yaml"
        model.write_text(json.dumps({"file_format": "definition/2", "attributes": [attr],
                                     "attribute_groups": [declaration]}))
        output = work / f"stock-{label}"
        reference = subprocess.run(
            [stock, "--quiet", "--config", cfg, "registry", "package", "--v2", "--skip-policies",
             "--resolved-registry-uri", "resolved.yaml", "--diagnostic-format", "json",
             "-r", source, "-o", output], **options)
        raw = work / "model.cue"
        imported = subprocess.run(
            [cue, "import", "-f", "-p", "registry", "--list", "-l", '_directoryDefinitions:"model.yaml":',
             "yaml:", model, "-o", raw], **options)
        assert imported.returncode == 0, imported
        pub = work / "pub.cue"
        pub.write_text("package registry\npublication: {schema_url: " + json.dumps(url)
                       + ", stability: \"stable\"}\n")
        contracts = [module / f"{f}.cue" for f in ("registry", "import-v2", "directory-check")]
        for projection, expr in (([], "resolvedRegistry"), ([module / "package.cue"],
                                                            "publicationArtifacts.resolved")):
            native = subprocess.run([cue, "export", *contracts, *projection, raw, pub, "-e", expr], **options)
            if diagnostic is not None:
                assert reference.returncode == native.returncode == 1, (reference, native)
                assert not native.stdout and not output.exists(), (reference, native)
                assert diagnostic.encode() in native.stderr and diagnostic.encode() in reference.stderr, (label, native.stderr, reference.stderr)
            else:
                assert reference.returncode == native.returncode == 0, (reference, native)
                if projection:
                    assert canonical_wire(json.loads(native.stdout)) == canonical_wire(
                        lock["decode"](cue, output / "resolved.yaml"))

    for visibility in ("internal", "public"):
        authored = {**group, "visibility": visibility}
        if visibility == "public":
            authored.update(brief="Public group.", stability="stable")
        check(visibility, authored)
        untagged = copy.deepcopy(authored)
        del untagged["visibility"]
        check(f"{visibility}-missing-tag", untagged, "visibility")
        check(f"{visibility}-null-tag", {**authored, "visibility": None}, "null")
        for key, value in (("retain_legacy_catalog", True), ("legacy_clear_binding_notes", {"lab.id": True})):
            check(f"{visibility}-{key}", {**authored, key: value}, key)

print("Raw V2 group visibility is authored, with stock internal/public parity and no private markers.")
PY
