#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
cue=${CUE:-cue}
python3 - "$cue" <<'PYTHON'
"""Exercise the experimental key-only CUE boundary, not native CLI admission."""
import copy
import json
from pathlib import Path
import subprocess
import sys
import tempfile

cue = sys.argv[1]
prefixes = ("span:0/attribute:0", "span:0/event:0/attribute:0",
            "span:0/event:1/attribute:0", "span:0/event:1/attribute:1",
            "span:1/event:0/attribute:0")
# Same mechanisms checked against stock in test-live-advice-span-event-oracle:
# parent-bound, same-name event-unbound, group-bound nested event. Add duplicate
# occurrences and a second parent with the same name to test batch identity.
spans = [
    {"name": "advise-parent", "attributes": [{"key": "lab.active"}], "events": [
        {"name": "lab.event", "attributes": [{"key": "lab.active"}]},
        {"name": "nested-match", "attributes": [{"key": "lab.active"}, {"key": "lab.active"}]},
        {"name": "empty", "attributes": []},
    ]},
    {"name": "advise-parent", "attributes": [], "events": [
        {"name": "nested-match", "attributes": [{"key": "lab.active"}]},
    ]},
]
states = ("bound", "unbound", "bound", "bound", "unbound")
# Reverse map order intentionally. An ordered zip would assign lookup hits to
# the wrong events, despite covering the exact same occurrence IDs.
lookups = {
    name: {"hit": state == "bound", "attributeKey": "lab.active"}
    for name, state in reversed(list(zip(prefixes, states)))
}

with tempfile.TemporaryDirectory() as tmp:
    source = Path(tmp) / "facts.cue"

    def project(observed, measured, *, error=None):
        source.write_text("package registry\n"
                          f"_replayKeySpans: {json.dumps(observed)}\n"
                          f"_replayOccurrenceLookups: {json.dumps(measured)}\n")
        process = subprocess.run(
            [cue, "export", "cue-native/live-span-event-observations.cue", str(source),
             "-e", "liveSpanEventKeyObservations"],
            capture_output=True, text=True,
        )
        if error is not None:
            assert process.returncode != 0 and not process.stdout and error in process.stderr, process
            return None
        assert process.returncode == 0, process.stderr
        return json.loads(process.stdout)["occurrences"]

    out = project(spans, lookups)
    assert project([], {}) == []
    assert [record["id"] for record in out] == list(prefixes)
    assert [record["lookup"]["state"] for record in out] == list(states)
    assert all(record["attributeKey"] == "lab.active" for record in out)
    assert all(record["attribution"] == {"signalType": "span", "signalName": "advise-parent"}
               for record in out)
    assert out[0]["sample"] == {"kind": "span", "spanIndex": 0, "attributeIndex": 0}
    assert out[1]["sample"] == {"kind": "span_event", "spanIndex": 0, "eventIndex": 0,
                                "eventName": "lab.event", "attributeIndex": 0}
    assert out[3]["sample"] == {"kind": "span_event", "spanIndex": 0, "eventIndex": 1,
                                "eventName": "nested-match", "attributeIndex": 1}
    assert out[4]["sample"] == {"kind": "span_event", "spanIndex": 1, "eventIndex": 0,
                                "eventName": "nested-match", "attributeIndex": 0}

    id_error = "lookup evidence does not cover the exact observed occurrence IDs"
    missing = {key: value for key, value in lookups.items() if key != prefixes[2]}
    project(spans, missing, error=id_error)
    extra = dict(lookups, unknown=lookups[prefixes[2]])
    project(spans, extra, error=id_error)
    swapped = dict(missing, unknown=lookups[prefixes[2]])
    project(spans, swapped, error=id_error)
    wrong_key = copy.deepcopy(lookups)
    wrong_key[prefixes[2]]["attributeKey"] = "old.value"
    project(spans, wrong_key, error="measured lookup key does not match observed occurrence")
    incomplete = copy.deepcopy(lookups)
    del incomplete[prefixes[2]]["hit"]
    project(spans, incomplete, error="non-concrete value bool")
    absent_key = copy.deepcopy(lookups)
    del absent_key[prefixes[2]]["attributeKey"]
    project(spans, absent_key, error="non-concrete value string")
    injected = copy.deepcopy(lookups)
    injected[prefixes[2]]["eventName"] = "not-the-event"
    project(spans, injected, error="field not allowed")
    hidden_hit = copy.deepcopy(spans)
    hidden_hit[0]["events"][0]["attributes"][0]["hit"] = True
    project(hidden_hit, lookups, error="hit: field not allowed")
    wrong_shape = copy.deepcopy(spans)
    wrong_shape[0]["events"][0]["signal_name"] = "not-the-parent"
    project(wrong_shape, lookups, error="signal_name: field not allowed")
PYTHON
printf '%s\n' 'Span event key observations: exact occurrence coverage, independent lookup, and parent attribution.'
