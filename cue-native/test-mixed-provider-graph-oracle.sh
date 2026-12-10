#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Stock-only evidence for a mixed graph. It is not a native resolution test.
set -eu
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
printf "[resolve.schema_url_overrides]\n" >"$tmp/config.toml"
stock=${WEAVER:-weaver}
test "$("$stock" --version)" = "weaver 0.29.0"
cue=${CUE:-cue}
manifest() {
 printf '"%s" = "%s"\n' "https://graphs.example/$1/1.0.0" "$tmp/$1-pkg" >>"$tmp/config.toml"
 mkdir "$tmp/$1"
 cat >"$tmp/$1/manifest.yaml" <<EOF
file_format: definition_manifest/2.0
schema_url: https://graphs.example/$1/1.0.0
stability: stable
EOF
}
dep() {
 if ! grep -q '^dependencies:' "$tmp/$1/manifest.yaml"; then printf 'dependencies:\n' >>"$tmp/$1/manifest.yaml"; fi
 cat >>"$tmp/$1/manifest.yaml" <<EOF
  - schema_url: https://graphs.example/$2/1.0.0
    registry_path: '$tmp/$2-pkg'
EOF
}
pkg() {
 "$stock" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies --diagnostic-format json --diagnostic-stdout --resolved-registry-uri resolved.yaml -r "$tmp/$1" -o "$tmp/$1-pkg" >"$tmp/$1-errors.json" || { cat "$tmp/$1-errors.json"; return 1; }
 "$cue" export "$tmp/$1-pkg/resolved.yaml" >"$tmp/$1.json"
 "$cue" export "$tmp/$1-pkg/manifest.yaml" >"$tmp/$1-manifest.json"
}
manifest metric
cat >"$tmp/metric/model.yaml" <<'YAML'
file_format: definition/2
attributes:
  - key: lab.code
    type: int
    brief: Metric code.
    stability: stable
    examples: [9007199254740993]
metrics:
  - name: lab.shared
    instrument: counter
    unit: '{call}'
    brief: Shared counter.
    stability: stable
    attributes:
      - ref: lab.code
        requirement_level: required
YAML
manifest event
cat >"$tmp/event/model.yaml" <<'YAML'
file_format: definition/2
attributes:
  - key: lab.code
    type: string
    brief: Event code.
    stability: stable
    examples: [event-code]
events:
  - name: lab.shared
    brief: Shared event.
    stability: stable
    requirement_level: recommended
    attributes:
      - ref: lab.code
        requirement_level:
          conditionally_required: when active
  - name: lab.excluded
    brief: Excluded event.
    stability: stable
    annotations:
      dependency_resolution:
        exclude: true
YAML
pkg metric
pkg event
manifest relay-m
dep relay-m metric
cat >"$tmp/relay-m/model.yaml" <<'YAML'
file_format: definition/2
imports:
  metrics: ['lab.*']
YAML
manifest relay-e
dep relay-e event
cat >"$tmp/relay-e/model.yaml" <<'YAML'
file_format: definition/2
imports:
  events: ['lab.*']
YAML
pkg relay-m
pkg relay-e
for root in root-forward root-reverse; do
 manifest "$root"
 if [ "$root" = root-forward ]; then
  dep "$root" relay-m
  dep "$root" relay-e
 else
  dep "$root" relay-e
  dep "$root" relay-m
 fi
 cat >"$tmp/$root/model.yaml" <<'YAML'
file_format: definition/2
imports:
  metrics: ['lab.sh*', 'lab.shared', 'lab.absent*', 'lab.absent*']
  events: ['lab.shared', 'lab.excluded', 'lab.absent*', 'lab.absent*']
YAML
 pkg "$root"
done
# A branch carrying metrics also offers any events it publishes; stock
# does not treat another branch as the sole provider of the event category.
manifest mixed-relay
dep mixed-relay metric
cat >"$tmp/mixed-relay/model.yaml" <<'YAML'
file_format: definition/2
imports:
  metrics: ['lab.*']
events:
  - name: lab.shared
    brief: Rival event on the metric branch.
    stability: stable
YAML
pkg mixed-relay
manifest rival-root
dep rival-root mixed-relay
dep rival-root relay-e
cp "$tmp/root-forward/model.yaml" "$tmp/rival-root/model.yaml"
if "$stock" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies \
    --diagnostic-format json --diagnostic-stdout --resolved-registry-uri resolved.yaml \
    -r "$tmp/rival-root" -o "$tmp/rival-root-pkg" >"$tmp/rival-root-errors.json"; then
    echo "Stock unexpectedly ignored the event offered on the metric branch" >&2
    exit 1
fi
test ! -e "$tmp/rival-root-pkg/resolved.yaml"
test ! -e "$tmp/rival-root-pkg/manifest.yaml"
python3 - "$tmp" <<'PY'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
def get(file):
    return json.loads((root / f"{file}.json").read_text())
def url(name):
    return f"https://graphs.example/{name}/1.0.0"

packages = []
for direction, order in [("forward", ["relay-m", "relay-e"]), ("reverse", ["relay-e", "relay-m"])]:
    stem = f"root-{direction}"
    wire = get(stem)
    assert wire.pop("schema_url") == url(stem)
    assert get(f"{stem}-manifest")["dependencies"] == [{"schema_url": url(dep)} for dep in order]
    assert wire["dependencies"] == [url(dep) for dep in ("event", "metric", "relay-e", "relay-m")]
    catalog = wire["attribute_catalog"]
    metric, = wire["registry"]["metrics"]
    event, = wire["registry"]["events"]
    assert metric["name"] == event["name"] == "lab.shared"
    assert wire["registry"]["attributes"] == []
    assert "requirement_level" not in metric
    assert event["requirement_level"] == "recommended"
    for signal, owner, tag, example, requirement in [
        (metric, "metric", "int", 9007199254740993, "required"),
        (event, "event", "string", "event-code", {"conditionally_required": "when active"}),
    ]:
        binding, = signal["attributes"]
        assert binding["requirement_level"] == requirement
        row = catalog[binding["base"]]
        assert row["key"] == "lab.code" and row["type"] == tag and row["examples"] == [example]
        assert row["provenance"] == signal["provenance"]
        assert wire["dependencies"][row["provenance"]["source"]] == url(owner)
    assert wire["refinements"]["metrics"] == [{"id": "lab.shared", **metric}]
    assert wire["refinements"]["events"] == [{"id": "lab.shared", **event}]
    observed = [d["error"]["UnmatchedImport"] for d in get(f"{stem}-errors") if "UnmatchedImport" in d["error"]]
    assert observed == [{"pattern": pattern, "signal": kind} for kind, pattern in [
        ("metrics", "lab.absent*"), ("metrics", "lab.absent*"),
        ("events", "lab.excluded"), ("events", "lab.absent*"), ("events", "lab.absent*"),
    ]]
    packages.append(wire)
assert packages[0] == packages[1]

rival = [item["error"] for item in get("rival-root-errors")]
compound, = [item["Resolver"]["CompoundError"] for item in rival]
rival = compound
duplicate, = [row["DuplicateGroupId"] for row in rival if "DuplicateGroupId" in row]
assert duplicate["group_id"] == "event.lab.shared"
assert {row["schema_url"] for row in duplicate["provenances"]} == {url("mixed-relay"), url("event")}
name, = [row["DuplicateGroupName"] for row in rival if "DuplicateGroupName" in row]
assert name["group_name"] == "lab.shared"
PY

printf "%s\n" "Stock mixed-provider graph: kind-qualified owners, ordered edges, and opposite-kind collision refusal."
