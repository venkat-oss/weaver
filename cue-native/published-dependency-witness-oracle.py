#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Check historical wire attribution without making it a graph input."""

import copy
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve().parent
ORACLE = runpy.run_path(str(HERE / "staged-dependency-payload-oracle.py"))
ENV = ORACLE["ENV"]
require = ORACLE["require"]
A, B, OLD, NEW = [
    ORACLE["ORIGIN"] + part for part in ("a/0.1.0", "b/0.1.0", "c/1.1.0", "c/1.2.0")
]


def run_cue(cue, directory, name, model, refusal=None):
    src = directory / f"{name}.cue"
    src.write_text(
        "package registry\npublishedDependencyWitnessInput: "
        + json.dumps(model)
        + "\n",
        encoding="utf-8",
    )
    proc = subprocess.run(
        [
            cue, "export",
            *(HERE / f"{name}.cue" for name in (
                "registry",
                "staged-dependency-graph",
                "staged-dependency-payload",
                "published-dependency-witness",
            )),
            src, "-e", "publishedDependencyWitness",
        ],
        env=ENV, capture_output=True, timeout=60,
    )
    if refusal is None:
        require(proc.returncode == 0 and not proc.stderr, f"{name}: {proc.stderr!r}")
        return json.loads(proc.stdout)
    require(
        proc.returncode == 1 and not proc.stdout and refusal in proc.stderr.decode(),
        f"{name}: expected refusal {refusal!r}; got {proc.returncode}, {proc.stderr!r}",
    )
    return None


def main():
    cue = ORACLE["executable"](os.environ.get("CUE", "cue"))
    with TemporaryDirectory(prefix="weaver-published-closure-") as tmp:
        work = Path(tmp)
        evidence = work / "stock"
        proc = subprocess.run(
            [sys.executable, HERE / "staged-dependency-payload-oracle.py",
             "--stock-only", "--evidence", evidence],
            env=os.environ.copy(), capture_output=True, timeout=90,
        )
        require(proc.returncode == 0, f"stock evidence staging failed: {proc.stderr!r}")
        case = ORACLE["PUBLISHED"]
        staged = json.loads((evidence / case / "staged-input.json").read_bytes())
        stock = json.loads((evidence / "result.json").read_bytes())["cases"][case]
        model = {
            "packages": {
                url: {"authored": headers["manifest"], "wire": staged["stagedDependencyWire"][url]}
                for url, headers in staged["stagedDependencyGraphInput"]["packages"].items()
            },
            "symbols": [
                {"container": via, "key": key}
                for via, key in zip((A, B), staged["stagedDependencySymbols"], strict=True)
            ],
        }
        expected_observed = [
            {**model["symbols"][0], "observed_owner": OLD, "authored_direct": False, "payload_match": True},
            {**model["symbols"][1], "observed_owner": NEW, "authored_direct": True, "payload_match": True},
        ]
        require(
            stock["stockPayloads"][0]["binding"]["selected_owner"] == NEW,
            "lock no longer proves stock's current selection differs from historical owner",
        )
        result = run_cue(cue, work, "pristine", model)
        require(result == {
            "containers": {
                A: {"authored_direct": [], "historical_wire_closure": [OLD]},
                B: {"authored_direct": [NEW], "historical_wire_closure": [NEW]},
                OLD: {"authored_direct": [], "historical_wire_closure": []},
                NEW: {"authored_direct": [], "historical_wire_closure": []},
            },
            "symbols": expected_observed,
        }, f"historical observation differs: {result!r}")
        # Package-map order cannot change historical ownership. Physical wire
        # closure order is deliberately NOT normalized.
        reversed_packages = {**model, "packages": dict(reversed(list(model["packages"].items())))}
        require(run_cue(cue, work, "reversed-input", reversed_packages) == result,
                "package-map order changed witness")

        bad = copy.deepcopy(model)
        del bad["packages"][OLD]
        run_cue(cue, work, "missing-independent-owner", bad, "missing independent published owner")

        bad = copy.deepcopy(model)
        bad["packages"][A]["wire"]["registry"]["metrics"][0]["brief"] = "Not the defining row"
        run_cue(cue, work, "changed-offer", bad, "payload_match")

        bad = copy.deepcopy(model)
        bad["packages"][A]["wire"]["attribute_catalog"][0]["brief"] = "Not the defining attribute"
        run_cue(cue, work, "changed-binding", bad, "payload_match")

        bad = copy.deepcopy(model)
        bad["packages"][OLD]["wire"]["registry"]["metrics"] = []
        run_cue(cue, work, "missing-defining-row", bad, "incompatible list lengths")

        bad = copy.deepcopy(model)
        offer_rows = bad["packages"][A]["wire"]["registry"]["metrics"]
        offer_rows.append(copy.deepcopy(offer_rows[0]))
        run_cue(cue, work, "duplicate-offer", bad, "incompatible list lengths")

        bad = copy.deepcopy(model)
        bad["packages"][A]["wire"]["registry"]["metrics"][0]["provenance"]["source"] = 1
        run_cue(cue, work, "bad-physical-index", bad, "index out of range")

        bad = copy.deepcopy(model)
        bad["packages"][OLD]["authored"]["schema_url"] = NEW
        run_cue(cue, work, "wrong-artifact-identity", bad, "published package identity differs")

        bad = copy.deepcopy(model)
        defining = bad["packages"][OLD]["wire"]
        defining["dependencies"] = [NEW]
        defining["registry"]["metrics"][0]["provenance"] = {"source": 0}
        run_cue(cue, work, "relay-as-independent-owner", bad, "provenance")
    print("Verified pristine published wire history and exact independent owner; no synthesized edge or selection.")


if __name__ == "__main__":
    main()
