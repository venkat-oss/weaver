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

here = Path.cwd()
lock = runpy.run_path(str(here / "locked-stock-graph.py"))
stock = lock["executable"](os.environ.get("WEAVER", "weaver"))
cue = lock["executable"](os.environ.get("CUE", "cue"))
assert lock["file_sha"](stock) == lock["STOCK"]
assert subprocess.check_output([cue, "version"], text=True).splitlines()[0] == "cue version v0.17.1"
base = "https://example.test/"
origin = base + "provider/1.0.0"
relay = base + "relay/1.0.0"
key = {"kind": "event", "namespace": "base", "id": "lab.request"}
file = "resolved.yaml"

with TemporaryDirectory(prefix="weaver-staged-event-snapshot-") as tmp:
    work = Path(tmp)
    config = work / "weaver.toml"
    config.touch()

    def stock_package(label, url, model, dep=None):
        authored = work / label
        published = work / f"{label}-package"
        authored.mkdir()
        manifest = {"file_format": "definition_manifest/2.0", "schema_url": url}
        if dep:
            manifest["dependencies"] = [{"schema_url": dep, "registry_path": str(work / "provider-package")}]
        # JSON is a YAML subset and keeps exact integer examples.
        (authored / "manifest.yaml").write_text(json.dumps(manifest))
        (authored / "semconv.yaml").write_text(json.dumps({"file_format": "definition/2", **model}))
        subprocess.run([stock, "--quiet", "--config", config, "registry", "package", "--v2",
                        "--skip-policies", "-r", authored, "-o", published,
                        "--resolved-registry-uri", file], cwd=work, env=lock["ENV"],
                       capture_output=True, check=True, timeout=15)
        return lock["decode"](cue, published / file)

    attrs = [{"key": name, "brief": name, "type": "int", "stability": "stable",
              "examples": [example]} for name, example in (("lab.z", 9007199254740993), ("lab.a", 1))]
    links = [{"ref": "lab.z", "requirement_level": "required"},
             {"ref": "lab.a", "requirement_level": "recommended"}]
    event = {"name": key["id"], "stability": "stable", "brief": "Owned event.",
             "requirement_level": "opt_in", "attributes": links}
    implicit = {"name": "lab.implicit", "stability": "development", "brief": "Implicit requirement."}
    metric = {"name": key["id"], "stability": "stable", "brief": "Different kind.",
              "unit": "1", "instrument": "counter", "attributes": links}
    provider = stock_package("provider", origin, {
        "attributes": attrs, "events": [event, implicit], "metrics": [metric],
        "event_refinements": [{"id": "lab.named", "ref": key["id"], "note": "Not a base alias."}],
    })
    offered = stock_package("relay", relay, {"imports": {"events": ["lab.*"], "metrics": ["lab.*"]}}, origin)

    def snapshot(document, selector=key, failure=None):
        source = work / "snapshot.cue"
        source.write_text("package registry\nresult: (#StagedBaseSnapshot & {key: "
                          + json.dumps(selector) + ", document: " + json.dumps(document) + "}).result\n")
        args = [cue, "export", here / "registry.cue", here / "staged-dependency-graph.cue",
                here / "staged-dependency-payload.cue", source, "-e", "result"]
        got = subprocess.run(args, env=lock["ENV"], capture_output=True, timeout=15)
        if failure is not None:
            assert got.returncode != 0 and not got.stdout and failure in got.stderr.decode(), got
            return
        assert got.returncode == 0, got
        return json.loads(got.stdout)

    expected = snapshot(provider)
    assert expected == snapshot(offered)
    assert expected["owner"] == expected["payload"]["provenance"]["source"] == origin
    assert expected["payload"]["name"] == expected["refinement_id"] == key["id"]
    assert expected["explicit_requirement"] == {"requirement_level": "opt_in"}
    row, = [row for row in offered["registry"]["events"] if row["name"] == key["id"]]
    assert len(row["attributes"]) == 2
    assert expected["binding_order"] == [offered["attribute_catalog"][ref["base"]]["key"]
                                         for ref in row["attributes"]]
    assert expected["payload"]["attributes"]["lab.z"]["examples"] == [9007199254740993]
    assert expected["payload"]["attributes"]["lab.z"]["requirement_level"] == "required"
    implicit_proof = snapshot(provider, {**key, "id": "lab.implicit"})
    assert implicit_proof["explicit_requirement"] == {}
    assert implicit_proof["payload"]["requirement_level"] == "recommended"
    assert snapshot(offered, {**key, "kind": "metric"})["payload"]["brief"] == "Different kind."

    def alias(document):
        row, = [row for row in document["refinements"]["events"] if row["id"] == key["id"]]
        return row

    inconsistent = copy.deepcopy(offered)
    alias(inconsistent)["name"] = "lab.named"
    snapshot(inconsistent, failure="conflicting values")
    inconsistent = copy.deepcopy(provider)
    alias(inconsistent)["id"] = "lab.not_alias"
    snapshot(inconsistent, failure="incompatible list lengths")
    inconsistent = copy.deepcopy(offered)
    alias(inconsistent).pop("provenance")
    snapshot(inconsistent, failure="local staged binding has no published base")
    inconsistent = copy.deepcopy(offered)
    implicit_alias, = [row for row in inconsistent["refinements"]["events"]
                       if row["id"] == "lab.implicit"]
    implicit_alias.pop("provenance")
    snapshot(inconsistent, {**key, "id": "lab.implicit"}, failure="refinement differs from base")
    inconsistent = copy.deepcopy(provider)
    alias(inconsistent)["attributes"].reverse()
    snapshot(inconsistent, failure="refinement differs from base")
    inconsistent = copy.deepcopy(provider)
    alias(inconsistent)["attributes"][0]["sampling_relevant"] = False
    snapshot(inconsistent, failure="event binding cannot carry span sampling metadata")
    inconsistent = copy.deepcopy(provider)
    alias(inconsistent)["entity_associations"] = []
    snapshot(inconsistent, failure="unsupported staged signal field entity_associations")
    inconsistent = copy.deepcopy(provider)
    alias(inconsistent)["links"] = []
    snapshot(inconsistent, failure="unsupported staged signal field links")

print("Pinned stock events and relayed same-ID aliases produce the same typed staged snapshot.")
PY
