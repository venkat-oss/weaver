#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
cd "$(dirname "$0")/.."
cue_bin=${CUE:-cue}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
model=cue-native/registry.cue
source=cue-native/testdata/entities/registry.cue
pub=cue-native/testdata/package/publication.cue

cat >"$tmp/overlay.cue" <<'CUE'
package registry
registry: {
	events: "app.completed": attributes: "service.name": note: "Only for this event."
	spans: "app.request": annotations: stability: policy_exceptions: ["base_exception"]
	span_refinements: "span.app.legacy": {
		ref: "app.request"
		annotations: compatibility: policy_exceptions: ["span_missing"]
	}
}
CUE
"$cue_bin" vet -c "$model" "$source" "$pub" "$tmp/overlay.cue"
"$cue_bin" export "$model" "$source" "$pub" "$tmp/overlay.cue" -e resolvedRegistry >"$tmp/model.json"
"$cue_bin" export "$model" "$source" "$pub" "$tmp/overlay.cue" cue-native/package.cue \
    -e publicationArtifacts >"$tmp/wire.json"
"$cue_bin" export "$model" "$source" -e resolvedRegistry >"$tmp/unpublished.json"
python3 - "$tmp/model.json" "$tmp/wire.json" "$tmp/unpublished.json" <<'PY'
import json
import sys
from pathlib import Path

model, package, unpublished = [json.loads(Path(path).read_text()) for path in sys.argv[1:]]
assert model["model_version"] == "weaver.cue/resolved/1"
assert "publication" not in unpublished
assert unpublished["dependencies"] == {"direct": [], "closure": [], "observed": {}}
assert model["dependencies"]["observed"] == {model["publication"]["schema_url"]: []}
event = model["events"]["app.completed"]
assert event["requirement_level"] == "recommended"
assert model["explicit_requirements"]["events"]["app.completed"] == {}
assert model["explicit_requirements"]["metrics"]["app.requests"] == {"requirement_level": "recommended"}
assert "note" not in model["attributes"]["local"]["service.name"]
assert "note" not in model["attributes"]["visible"]["service.name"]
assert event["attributes"]["service.name"]["note"] == "Only for this event."
assert model["entities"]["host"]["identity"][0]["key"] == "host.id"
event_refinements = model["refinements"]["events"]
assert event_refinements["app.inherited"]["overrides"] == []
assert event_refinements["app.inherited"]["resolved"]["entity_associations"] == [{"type": "host"}]
assert event_refinements["app.cleared"]["overrides"] == ["entity_associations"]
assert event_refinements["app.cleared"]["resolved"]["entity_associations"] == []
span_refinement = model["refinements"]["spans"]["app.legacy"]
assert span_refinement["sourceID"] == "span.app.legacy"
assert span_refinement["parent"] == "app.request"
assert span_refinement["resolved"]["kind"] == "server"
assert span_refinement["resolved"]["annotations"] == {
    "compatibility": {"policy_exceptions": ["span_missing"]},
    "stability": {"policy_exceptions": ["base_exception"]},
}
wire = package["resolved"]
event_wire = wire["registry"]["events"][0]
assert "requirement_level" not in event_wire
assert wire["registry"]["metrics"][0]["requirement_level"] == "recommended"
assert wire["attribute_catalog"][event_wire["attributes"][0]["base"]]["note"] == event["attributes"]["service.name"]["note"]
PY
printf 'package registry\nresolvedRegistry: metrics: "app.requests": name: "other.metric"\n' >"$tmp/invalid.cue"
if "$cue_bin" vet -c "$model" "$source" "$tmp/invalid.cue" >"$tmp/bad.log" 2>&1; then
    echo 'Contradictory resolved metric identity accepted' >&2
    exit 1
fi
grep -F 'resolvedRegistry.metrics."app.requests".name' "$tmp/bad.log" >/dev/null
printf '%s\n' 'Shared CUE model: canonical attributes, use-site metadata, explicit/default distinction, and refinement inheritance verified.'
