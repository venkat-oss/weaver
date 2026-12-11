#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Compare CUE-bound metric/span payloads with pinned stock graph packages."""

import argparse
import copy
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve().parent
LOCK = runpy.run_path(str(HERE / "locked-stock-graph.py"))
SOURCE = LOCK["SOURCE"]
LOCKED_INPUTS = LOCK["LOCKED_INPUTS"]
ENV = LOCK["ENV"]
require = LOCK["require"]
file_sha = LOCK["file_sha"]
tree_sha = LOCK["tree_sha"]
decode = LOCK["decode"]
executable = LOCK["executable"]
ORIGIN = "https://example.com/"
TRANSITIVE = "transitive-provenance"
AUTHORED = "compatible-version-conflict"
PUBLISHED = "compatible-version-conflict-published"
PROVIDERS = {
    TRANSITIVE: ("base", "middle"),
    AUTHORED: ("registry_a", "registry_b", "registry_c_v1_1", "registry_c_v1_2"),
    PUBLISHED: ("registry_a_published", "registry_b", "registry_c_v1_2"),
}
SYMBOLS = {
    TRANSITIVE: [("metric", "base.uptime", "middle/0.1.0", "base/1.0.0", "base/1.0.0")],
    AUTHORED: [
        ("metric", "c.metric.1", "a/0.1.0", "c/1.1.0", "c/1.2.0"),
        ("span", "c.span.2", "b/0.1.0", "c/1.2.0", "c/1.2.0"),
    ],
}
SYMBOLS[PUBLISHED] = SYMBOLS[AUTHORED]


def independently_package(stock, cue, work, case, path, target):
    relative = f"data/{case}/{path}"
    proc = subprocess.run(
        [stock, "--quiet", "--config", "weaver.toml", "registry", "package",
         "--v2", "--skip-policies", "--diagnostic-format", "json", "-r", relative,
         "--resolved-registry-uri", "resolved.yaml", "-o", target],
        cwd=work, env=ENV, capture_output=True, timeout=60,
    )
    require(proc.returncode == 0 and not proc.stdout, f"{relative}: {proc.stderr!r}")
    manifest = decode(cue, target / "manifest.yaml")
    wire = decode(cue, target / "resolved.yaml")
    return manifest, wire


def headers(manifest, wire):
    # An omitted physical dependency list legitimately decodes to an empty
    # list. Never infer authored direct edges from a wire closure.
    require(manifest["schema_url"] == wire["schema_url"], "inconsistent package owner")
    return {
        "manifest": {"schema_url": manifest["schema_url"],
                     "dependencies": [row["schema_url"] for row in manifest.get("dependencies", [])]},
        "wire": {"schema_url": wire["schema_url"],
                 "dependencies": wire.get("dependencies", [])},
    }


def owner(wire, row):
    provenance = row.get("provenance")
    if provenance is None:
        return wire["schema_url"]
    require(set(provenance) == {"source"}, f"unmodeled wire provenance: {provenance}")
    index = provenance["source"]
    closure = wire.get("dependencies", [])
    require(type(index) is int and 0 <= index < len(closure), f"invalid provenance index: {row}")
    return closure[index]


def expected_payload(root, kind, name):
    id_key = "name" if kind == "metric" else "type"
    signal, = [row for row in root["registry"][kind + "s"] if row[id_key] == name]
    bound = {}
    for ref in signal["attributes"]:
        index = ref["base"]
        catalog = root["attribute_catalog"]
        require(type(index) is int and 0 <= index < len(catalog), f"invalid catalog index: {ref}")
        attr = catalog[index]
        attr_key = attr["key"]
        require(attr_key not in bound, f"duplicate stock binding: {attr_key}")
        require(not ((set(attr) - {"provenance", "key"}) & (set(ref) - {"base"})),
                "unexpected colliding stock attr/ref payload")
        bound[attr_key] = {**{k: v for k, v in attr.items() if k not in {"key", "provenance"}},
                           **{k: v for k, v in ref.items() if k != "base"},
                           "provenance": {"source": owner(root, attr)}}
    projected = {k: v for k, v in signal.items() if k not in {"attributes", "provenance"}}
    projected.setdefault("requirement_level", "recommended")
    projected["attributes"] = bound
    if kind == "metric":
        projected["provenance"] = {"source": owner(root, signal)}
    return projected, owner(root, signal)


def run_cue(cue, evidence, label, model, success=True, diagnostic=None):
    path = evidence / f"{label}.cue"
    path.write_text("package registry\n" +
                    "".join(f"{name}: {json.dumps(payload)}\n" for name, payload in model.items()),
                    encoding="utf-8")
    proc = subprocess.run(
        [cue, "export", HERE / "registry.cue", HERE / "staged-dependency-graph.cue",
         HERE / "staged-dependency-payload.cue", path, "-e", "stagedDependencyPayload"],
        env=ENV, capture_output=True, timeout=60,
    )
    (evidence / f"{label}.stdout").write_bytes(proc.stdout)
    (evidence / f"{label}.stderr").write_bytes(proc.stderr)
    if success:
        require(proc.returncode == 0 and not proc.stderr, f"{label}: {proc.stderr!r}")
        return json.loads(proc.stdout)
    require(proc.returncode == 1 and not proc.stdout and proc.stderr,
            f"{label}: expected a typed refusal with no output, got {proc.returncode}")
    require(diagnostic is None or diagnostic in proc.stderr.decode(),
            f"{label}: wrong failure: {proc.stderr!r}")
    return {"exit": proc.returncode, "noOutput": True,
            "stderrSha256": file_sha(evidence / f"{label}.stderr")}


def run_case(stock, cue, work, evidence, case, stock_only, staged):
    root_case = LOCK["run_case"](stock, cue, work, "stock", case,
                                LOCKED_INPUTS[case][0], evidence)
    root_package = evidence / case / "stock" / "package"
    root_manifest = decode(cue, root_package / "manifest.yaml")
    stock_wire = decode(cue, root_package / "resolved.yaml")
    graph = {"root_schema_url": root_manifest["schema_url"], "direct": root_case["direct"],
             "packages": {}}
    wires = {}
    for rel in PROVIDERS[case]:
        if case == PUBLISHED and rel == "registry_a_published":
            # Use the pristine published pair itself, not a regenerated A.
            provider = work / "data" / case / rel
            manifest = decode(cue, provider / "manifest.yaml")
            wire = decode(cue, provider / manifest["resolved_registry_uri"])
        else:
            manifest, wire = independently_package(
                stock, cue, work, case, rel, evidence / case / "providers" / rel)
        url = manifest["schema_url"]
        require(url not in wires, f"duplicate staged owner: {url}")
        graph["packages"][url] = headers(manifest, wire)
        wires[url] = wire
    if case == PUBLISHED:
        # C v1.1's physical bytes are independently available from the
        # authored companion, never synthesized from the resolved A payload.
        url = ORIGIN + "c/1.1.0"
        graph["packages"][url] = copy.deepcopy(staged["stagedDependencyGraphInput"]["packages"][url])
        wires[url] = copy.deepcopy(staged["stagedDependencyWire"][url])
    model = {"stagedDependencyGraphInput": graph, "stagedDependencyWire": wires,
             "stagedDependencySymbols": [{"kind": kind, "namespace": "base", "id": name}
                                         for kind, name, *_ in SYMBOLS[case]]}
    case_result = {"stock": root_case, "native": "not-run"}
    expected = []
    for symbol, (kind, name, via, original, selected) in zip(
            model["stagedDependencySymbols"], SYMBOLS[case], strict=True):
        payload, stock_owner = expected_payload(stock_wire, kind, name)
        require(stock_owner == ORIGIN + selected, f"{case} stock selected wrong owner")
        expected.append({"binding": {"symbol": symbol, "selected_owner": stock_owner,
                                     "encounters": [{"via": ORIGIN + via,
                                                     "original_owner": ORIGIN + original}]},
                         "payload": payload})
    case_result["stockPayloads"] = expected
    (evidence / case / "staged-input.json").write_text(json.dumps(model, indent=2) + "\n")
    if stock_only:
        return case_result, model
    if case == PUBLISHED:
        a = graph["packages"][ORIGIN + "a/0.1.0"]
        require(a["manifest"]["dependencies"] == [] and
                a["wire"]["dependencies"] == [ORIGIN + "c/1.1.0"], "published witness changed")
        case_result["native"] = run_cue(cue, evidence, case, model, success=False,
                                         diagnostic="staged wire closure differs")
        case_result["native"]["reason"] = "published A omitted the authored edge for its wire dependency"
    else:
        result = run_cue(cue, evidence, case, model)
        require(result["graph"]["direct"] == root_case["direct"], f"{case}: direct edges changed")
        require(result["graph"]["closure"] == root_case["closure"], f"{case}: selected closure changed")
        require(result["graph"]["original_closure"] == sorted(wires),
                f"{case}: original closure lost a provider")
        require(result["symbols"] == expected,
                f"{case}: native payload or binding differs from stock:\n{result['symbols']}\n{expected}")
        case_result["native"] = {"payloads": result["symbols"], "graph": result["graph"],
                                 "stdoutSha256": file_sha(evidence / f"{case}.stdout")}
    if case == AUTHORED:
        bad = copy.deepcopy(model)
        old, new = [ORIGIN + "c/" + v for v in ("1.1.0", "1.2.0")]
        del bad["stagedDependencyWire"][new]["registry"]["metrics"][0]
        # The selected provider still witnesses the header and original
        # C v1.1 still holds the same symbol, so falling back is detectable.
        require(len(bad["stagedDependencyWire"][old]["registry"]["metrics"]) == 1,
                "missing-winner case needs a valid superseded fallback")
        case_result["missingWinner"] = run_cue(
            cue, evidence, "missing-selected-metric", bad, success=False,
            diagnostic="selected staged owner has no unique symbol")

        forged = copy.deepcopy(model)
        offer = forged["stagedDependencyWire"][ORIGIN + "a/0.1.0"]["registry"]["metrics"][0]
        offer["brief"] = "Altered re-export, same declared owner."
        case_result["forgedOffer"] = run_cue(
            cue, evidence, "forged-original-offer", forged, success=False,
            diagnostic="staged offer payload differs from defining owner")

        mismatched = copy.deepcopy(model)
        mismatched["stagedDependencyWire"][ORIGIN + "a/0.1.0"]["dependencies"] = [new]
        case_result["independentHeaderMismatch"] = run_cue(
            cue, evidence, "mismatched-wire-dependencies", mismatched, success=False,
            diagnostic="staged payload dependencies disagree with wire header")
    return case_result, model


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--evidence", type=Path, help="new evidence directory outside the checkout")
    parser.add_argument("--stock-only", action="store_true", help="stage independently pinned stock packages")
    args = parser.parse_args()
    cue = executable(os.environ.get("CUE", "cue"))
    stock = executable(os.environ.get("WEAVER", "weaver"))
    stock_hash = file_sha(stock)
    cue_hash = file_sha(cue)
    require(stock_hash == LOCK["STOCK"], "not the pinned stock Weaver executable")
    require(subprocess.check_output([cue, "version"], env=ENV, text=True, timeout=10)
            .splitlines()[0] == "cue version v0.17.1", "not pinned CUE 0.17.1")
    with TemporaryDirectory(prefix="weaver-graph-payload-") as tmp:
        work = Path(tmp)
        evidence = args.evidence.resolve() if args.evidence else work / "evidence"
        require(not evidence.is_relative_to(HERE.parent), "evidence must be outside the checkout")
        evidence.mkdir()
        (work / "weaver.toml").touch()
        cases = {}
        authored = None
        for case in PROVIDERS:
            expected_sha = LOCKED_INPUTS[case][1]
            require(tree_sha(SOURCE / case) == expected_sha, f"pristine case changed: {case}")
            shutil.copytree(SOURCE / case, work / "data" / case)
            cases[case], model = run_case(stock, cue, work, evidence, case,
                                          args.stock_only, authored)
            if case == AUTHORED:
                authored = model
            require(tree_sha(work / "data" / case) == expected_sha, f"staged source changed: {case}")
        require(cases[PUBLISHED]["stockPayloads"] == cases[AUTHORED]["stockPayloads"],
                "pristine published/authored stock payloads differ")
        require(file_sha(stock) == stock_hash and file_sha(cue) == cue_hash,
                "oracle executable drift")
        (evidence / "result.json").write_text(json.dumps({
            "stockSha256": stock_hash, "cueSha256": cue_hash, "cases": cases,
            "scope": "staged CUE base metric/span only; no CLI production binding",
        }, indent=2) + "\n")
    print("Verified pristine stock payload evidence" +
          ("." if args.stock_only else
           "; staged CUE transitive and authored diamond match, incomplete witness and missing winner refuse."))


if __name__ == "__main__":
    main()
