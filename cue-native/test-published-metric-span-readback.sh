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
import shutil
import subprocess
from tempfile import TemporaryDirectory

here = Path.cwd()
oracle = runpy.run_path("staged-dependency-payload-oracle.py")
cue = oracle["executable"](os.environ.get("CUE", "cue"))
stock = oracle["executable"](os.environ.get("WEAVER", "weaver"))
assert oracle["file_sha"](stock) == oracle["LOCK"]["STOCK"]
assert subprocess.check_output([cue, "version"], text=True).splitlines()[0] == "cue version v0.17.1"
fixtures = oracle["SOURCE"]
case = oracle["PUBLISHED"]
base = "https://example.com/"
a, b, old, new = [base + name for name in ("a/0.1.0", "b/0.1.0", "c/1.1.0", "c/1.2.0")]
modules = ["registry", "staged-dependency-graph", "staged-dependency-payload",
           "published-dependency-witness", "published-metric-span-readback"]


def qualify(work, request, supplied, label, failure=None):
    snapshot = work / f"{label}.cue"
    snapshot.write_text("package registry\npublishedPairReadbackRequest: " + json.dumps(request)
                        + "\npublishedDependencyWitnessInput: packages: " + json.dumps(supplied) + "\n")
    proc = subprocess.run(
        [cue, "export", *[here / (name + ".cue") for name in modules], snapshot,
         "-e", "publishedMetricSpanReadback"], capture_output=True, timeout=20,
        env={**os.environ, "CUE_REGISTRY": "none"})
    if failure:
        assert proc.returncode == 1 and not proc.stdout and failure in proc.stderr.decode(), proc
        return None
    assert proc.returncode == 0 and not proc.stderr, proc
    return json.loads(proc.stdout)


def assert_report(report, authored, stock_wire, expected_slots, packages):
    history, current = report["history"], report["current"]
    assert history["containers"][a] == {"authored_direct": [], "historical_wire_closure": [old]}
    assert history["containers"][b] == {"authored_direct": [new], "historical_wire_closure": [new]}
    assert history["symbols"] == [
        {"container": a, "key": expected_slots[0]["binding"]["symbol"], "observed_owner": old,
         "authored_direct": False, "payload_match": True},
        {"container": b, "key": expected_slots[1]["binding"]["symbol"], "observed_owner": new,
         "authored_direct": True, "payload_match": True},
    ]
    graph = current["graph"]
    assert graph["direct"] == authored["dependencies"] and graph["root_schema_url"] == authored["schema_url"]
    assert graph["observed"] == {graph["root_schema_url"]: authored["dependencies"],
                                 a: [], b: [new], old: [], new: []}
    assert graph["closure"] == stock_wire["dependencies"] == [a, b, new]
    assert {r["binding"]["selected_owner"] for r in current["symbols"]} == {new}
    for current_row, expected in zip(current["symbols"], expected_slots, strict=True):
        selector = expected["binding"]["symbol"]
        kind, identifier = selector["kind"], selector["id"]
        id_key = "name" if kind == "metric" else "type"
        selected_doc = packages[new]["wire"]
        stock_row, = [row for row in stock_wire["registry"][kind + "s"] if row[id_key] == identifier]
        independent, = [row for row in selected_doc["registry"][kind + "s"] if row[id_key] == identifier]
        same = oracle["expected_payload"](selected_doc, kind, identifier)
        assert same == (expected["payload"], new)
        assert current_row["payload"] == expected["payload"] and current_row["binding"] == expected["binding"]
        assert current_row["explicit_requirement"] == {
            k: v for k, v in independent.items() if k == "requirement_level"
        } == {k: v for k, v in stock_row.items() if k == "requirement_level"}
        assert current_row["binding_order"] == [
            selected_doc["attribute_catalog"][link["base"]]["key"] for link in independent["attributes"]
        ] == [stock_wire["attribute_catalog"][link["base"]]["key"] for link in stock_row["attributes"]]


with TemporaryDirectory(prefix="weaver-published-pair-readback-") as tmp:
    work = Path(tmp)
    evidence = work / "evidence"
    subprocess.run([here / "test-staged-dependency-payload.sh", "--stock-only", "--evidence", evidence],
                   check=True, timeout=60, env={**os.environ, "CUE": str(cue), "WEAVER": str(stock)})
    stage = json.loads((evidence / case / "staged-input.json").read_bytes())
    staged_headers = stage["stagedDependencyGraphInput"]["packages"]
    packages = {owner: {"authored": evidence["manifest"], "wire": stage["stagedDependencyWire"][owner]}
                for owner, evidence in staged_headers.items()}
    source = fixtures / case / "main/registry/manifest.yaml"
    authored = oracle["decode"](cue, source)
    root = {"schema_url": authored["schema_url"], "dependencies": [d["schema_url"] for d in authored["dependencies"]]}
    selectors = stage["stagedDependencySymbols"]
    request = {"root": root, "metric": {"key": selectors[0], "container": a},
               "span": {"key": selectors[1], "container": b}}
    stock_package = evidence / case / "stock/package"
    stock_wire = oracle["decode"](cue, stock_package / "resolved.yaml")
    slots = json.loads((evidence / "result.json").read_bytes())["cases"][case]["stockPayloads"]
    assert_report(qualify(work, request, packages, "pristine"), root, stock_wire, slots, packages)

    # Reorder the authored root's explicit pins, not the selected closure.
    fixture = work / "data" / case
    shutil.copytree(fixtures / case, fixture)
    (work / "weaver.toml").touch()
    prefix, edges = source.read_text().split("dependencies:\n")
    ordered = edges.splitlines(keepends=True)
    assert len(ordered) == 4
    (fixture / "main/registry/manifest.yaml").write_text(
        prefix + "dependencies:\n" + "".join(ordered[2:] + ordered[:2]))
    _, reverse_wire = oracle["independently_package"](stock, cue, work, case, "main/registry", work / "stock-reverse")
    reverse = {**root, "dependencies": [b, a]}
    assert reverse_wire == stock_wire
    assert_report(qualify(work, {**request, "root": reverse}, packages, "reverse"),
                  reverse, reverse_wire, slots, packages)

    # The original strict staged resolver is neither replaced nor relaxed.
    oracle["run_cue"](cue, work, "strict-refuses", stage, success=False,
                      diagnostic="staged wire closure differs from witnessed selection")
    modified = copy.deepcopy(packages)
    modified[a]["authored"]["dependencies"] = [old]
    qualify(work, request, modified, "invented-edge",
            "published pair requires one historical-only branch and one authored current branch")
    modified = copy.deepcopy(packages)
    modified[a]["wire"]["dependencies"] = []
    qualify(work, request, modified, "missing-physical-closure", "index out of range")
    qualify(work, request, {k: v for k, v in packages.items() if k != old}, "missing-history",
            "missing independent published owner")
    modified = copy.deepcopy(packages)
    modified[new]["wire"]["registry"]["metrics"].clear()
    qualify(work, request, modified, "missing-winner", "selected published owner has no unique symbol")
    modified = copy.deepcopy(packages)
    modified[new]["wire"]["registry"]["metrics"][0]["annotations"] = {"dependency_resolution": {"exclude": True}}
    qualify(work, request, modified, "excluded-winner", "selected published symbol is excluded")
    modified = copy.deepcopy(packages)
    modified[a]["wire"]["registry"]["metrics"][0]["brief"] = "False historical value"
    qualify(work, request, modified, "forged-history", "payload_match")
print("Published historical provenance and current independently selected owner stay separate for both signals.")
PY
