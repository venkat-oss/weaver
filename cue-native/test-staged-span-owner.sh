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

HERE = Path.cwd()
oracle = runpy.run_path("staged-dependency-payload-oracle.py")
cue = oracle["executable"](os.environ.get("CUE", "cue"))
stock = oracle["executable"](os.environ.get("WEAVER", "weaver"))
require = oracle["require"]
decode = oracle["decode"]
file_sha = oracle["file_sha"]
owner = oracle["owner"]
require(file_sha(stock) == oracle["LOCK"]["STOCK"], "wrong stock SHA")
require(subprocess.check_output([cue, "version"], text=True).splitlines()[0] == "cue version v0.17.1",
        "wrong CUE version")
case = oracle["AUTHORED"]
old, new = ["https://example.com/c/" + v for v in ("1.1.0", "1.2.0")]
a, b = ["https://example.com/" + v + "/0.1.0" for v in ("a", "b")]


def read_stock(document, identifier):
    row, = [row for row in document["registry"]["spans"] if row["type"] == identifier]
    alias, = [row for row in document["refinements"]["spans"] if row["id"] == identifier]
    require({k: v for k, v in alias.items() if k != "id"} == row, "not valid self-shaped stock alias")
    payload, source = oracle["expected_payload"](document, "span", identifier)
    return {"owner": source, "payload": payload, "refinement_id": alias["id"],
            "binding_order": [document["attribute_catalog"][ref["base"]]["key"]
                              for ref in row.get("attributes", [])],
            "explicit_requirement": {k: v for k, v in row.items() if k == "requirement_level"}}


def invoke(model, test_dir, name, violation=None):
    data = test_dir / (name + "-input.json")
    report = test_dir / (name + "-report.json")
    data.write_text(json.dumps(model), encoding="utf-8")
    argv = [HERE / "verify-staged-span.sh", data, report]
    env = {**os.environ, "CUE": str(cue), "GOMAXPROCS": "2"}
    result = subprocess.run(argv, env=env, capture_output=True, timeout=60)
    if violation is not None:
        require(result.returncode != 0 and not result.stdout and not report.exists()
                and violation in result.stderr.decode(), f"{name}: {result}")
        report.write_bytes(b"do not replace\n")
    else:
        require(result.returncode == 0 and not result.stdout and not result.stderr, f"{name}: {result}")
    before = report.read_bytes(), report.stat().st_ino, report.stat().st_mtime_ns
    repeated = subprocess.run(argv, env=env, capture_output=True, timeout=30)
    require(repeated.returncode == 1 and not repeated.stdout and b"Output already exists" in repeated.stderr,
            f"did not refuse pre-existing report: {repeated}")
    require(before == (report.read_bytes(), report.stat().st_ino, report.stat().st_mtime_ns),
            "report was replaced")
    require(not list(test_dir.glob(".weaver-span-owner.*")), "adapter leaked stage")
    return json.loads(before[0]) if violation is None else None


def qualify(model, stock_root, identifier, via, original, work, tag):
    model = copy.deepcopy(model)
    model["stagedDependencySymbols"] = [{"kind": "span", "namespace": "base", "id": identifier}]
    receipt = invoke(model, work, tag)
    require(receipt["graph"]["direct"] == model["stagedDependencyGraphInput"]["direct"]
            and receipt["graph"]["closure"] == stock_root["dependencies"]
            and old in receipt["graph"]["original_closure"] and old not in receipt["graph"]["closure"],
            "original/authored and selected closures disagreed")
    require(receipt["binding"]["encounters"] == [{"via": via, "original_owner": original}]
            and receipt["binding"]["selected_owner"] == new, "span ownership mismatch")
    expected = read_stock(stock_root, identifier)
    require(receipt["selected_span"] == expected == read_stock(model["stagedDependencyWire"][new], identifier),
            "selected span/binding/alias not equal to independent stock")
    require(receipt["offered_spans"] == [{"via": via, **read_stock(model["stagedDependencyWire"][original], identifier)}],
            "original offer did not match independently derived stock origin")
    return model, expected


with TemporaryDirectory(prefix="weaver-span-owner-") as tmp:
    work = Path(tmp)
    (work / "weaver.toml").touch()
    staged = work / "pristine"
    subprocess.run([HERE / "test-staged-dependency-payload.sh", "--stock-only", "--evidence", staged],
                   check=True, timeout=60, env={**os.environ, "CUE": str(cue), "WEAVER": str(stock)})
    original = json.loads((staged / case / "staged-input.json").read_text())
    root = decode(cue, staged / case / "stock/package/resolved.yaml")
    qualify(original, root, "c.span.2", b, new, work, "pristine")
    # Derive the same authored topology with a distinct span offered by A
    # at old C. B still selects new C. Every package is built independently.
    fixture = work / "data" / case
    shutil.copytree(oracle["SOURCE"] / case, fixture)
    def append(rel, text):
        with (fixture / rel / "semconv.yaml").open("a", encoding="utf-8") as stream:
            stream.write(text + "\n")

    append("registry_a", "  spans:\n    - c.moving.span")
    append("main/registry", "    - c.moving.span")
    append("registry_c_v1_1", """\nspans:
  - type: c.moving.span
    kind: client
    brief: Old moving span
    stability: stable
    name: {note: "old"}
    attributes:
      - {ref: c.attr1, requirement_level: required}""")
    append("registry_c_v1_2", """  - type: c.moving.span
    kind: client
    brief: New moving span
    stability: stable
    name: {note: "new"}
    requirement_level: opt_in
    attributes:
      - {ref: c.attr2, requirement_level: recommended, sampling_relevant: true}
      - {ref: c.attr1, requirement_level: required}""")
    pack = oracle["independently_package"]
    manifest, root = pack(stock, cue, work, case, "main/registry", work / "derived-root")
    headers, wires = {}, {}
    for rel in oracle["PROVIDERS"][case]:
        provider, wire = pack(stock, cue, work, case, rel, work / rel)
        url = provider["schema_url"]
        headers[url], wires[url] = oracle["headers"](provider, wire), wire
    model = {"stagedDependencyGraphInput": {"root_schema_url": manifest["schema_url"],
              "direct": [dep["schema_url"] for dep in manifest["dependencies"]], "packages": headers},
             "stagedDependencyWire": wires}
    model, expected = qualify(model, root, "c.moving.span", a, old, work, "upgraded")
    require(expected["payload"]["brief"] == "New moving span" and len(expected["binding_order"]) == 2
            and expected["explicit_requirement"] == {"requirement_level": "opt_in"}
            and expected["payload"]["attributes"]["c.attr2"]["sampling_relevant"] is True,
            f"derived requirement/order/sampling was not actually exercised: {expected}")
    require(read_stock(wires[old], "c.moving.span")["explicit_requirement"] == {},
            "old span did not exercise omitted signal requirement")

    bad = copy.deepcopy(model)
    aliases = bad["stagedDependencyWire"][new]["refinements"]["spans"]
    selected, = [row for row in aliases if row["id"] == "c.moving.span"]
    selected["attributes"].reverse()
    invoke(bad, work, "reordered-alias", "staged same-ID span refinement differs from base")
    bad = copy.deepcopy(model)
    row, = [row for row in bad["stagedDependencyWire"][a]["refinements"]["spans"]
            if row["id"] == "c.moving.span"]
    row["requirement_level"] = "recommended"
    invoke(bad, work, "forged-explicit-requirement", "staged same-ID span refinement differs from base")
    bad = copy.deepcopy(model)
    registry = bad["stagedDependencyWire"][new]["registry"]
    registry["spans"] = [row for row in registry["spans"] if row["type"] != "c.moving.span"]
    invoke(bad, work, "missing-winner", "selected staged owner has no unique symbol")
print("Staged span owner, same-ID alias, ordered bindings and authored presence verified against stock.")
PY
