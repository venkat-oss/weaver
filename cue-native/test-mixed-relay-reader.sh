#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
module=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
printf "[resolve.schema_url_overrides]\n" >"$tmp/config.toml"
stock=${WEAVER:-weaver}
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
 "$module/read-mixed-relay.sh" metrics "$tmp/relay-m-pkg" "$tmp/metric-pkg" >"$tmp/reader-m.json"
 "$module/read-mixed-relay.sh" events "$tmp/relay-e-pkg" "$tmp/event-pkg" >"$tmp/reader-e.json"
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
# Changing a leaf-owned row or replacing its provenance with a false
# relay-local assertion must not produce even a partial catalog.
for bad in payload provenance; do
    mkdir "$tmp/bad-$bad"
    cp "$tmp/relay-e-pkg/manifest.yaml" "$tmp/bad-$bad/"
    case "$bad" in
      payload) sed 's/brief: Shared event[.]/brief: Changed at the relay./' "$tmp/relay-e-pkg/resolved.yaml" ;;
      provenance) sed "s/source: 0$/source: 1/" "$tmp/relay-e-pkg/resolved.yaml" ;;
    esac >"$tmp/bad-$bad/resolved.yaml"
    if cmp -s "$tmp/relay-e-pkg/resolved.yaml" "$tmp/bad-$bad/resolved.yaml"; then
        echo "Failed to mutate the published $bad negative" >&2
        exit 1
    fi
    if "$module/read-mixed-relay.sh" events "$tmp/bad-$bad" "$tmp/event-pkg" >"$tmp/refused.json" 2>"$tmp/refused.log"; then
        echo "CUE unexpectedly accepted inconsistent relay $bad" >&2
        exit 1
    fi
    test ! -s "$tmp/refused.json"
done

# Stock rejects a competing event on the metric branch. The bounded
# native reader refuses that branch rather than silently filtering it out.
if "$module/read-mixed-relay.sh" metrics "$tmp/mixed-relay-pkg" "$tmp/metric-pkg" >"$tmp/refused.json" 2>"$tmp/refused.log"; then
    echo "CUE unexpectedly accepted an opposite-kind offer" >&2
    exit 1
fi
test ! -s "$tmp/refused.json"
grep -F 'noOppositeBaseRows' "$tmp/refused.log" >/dev/null

python3 - "$tmp" <<'PYINPUT'
import json
from pathlib import Path
import sys

root = Path(sys.argv[1])
catalogs = {}
for role in ("m", "e"):
    branch = json.loads((root / f"reader-{role}.json").read_text())
    catalogs[branch["schema_url"]] = branch
for order, providers in [("forward", list(catalogs)), ("reverse", list(reversed(catalogs)))]:
    input = {"root": f"https://graphs.example/root-{order}/1.0.0",
             "providers": providers, "catalogs": catalogs}
    (root / f"input-{order}.json").write_text(json.dumps(input))
PYINPUT
for order in forward reverse; do
    "$cue" import -p registry -l mixedRelayInput: "$tmp/input-$order.json" -o "$tmp/input-$order.cue"
    "$cue" export "$module/registry.cue" "$module/mixed-relay-selection.cue" \
        "$tmp/input-$order.cue" -e mixedRelaySelectorProjection >"$tmp/native-$order.json"
done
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
    native = get(f"native-{direction}")
    graph = native["dependency_graph"]
    assert graph["direct"] == [url(dep) for dep in order]
    assert graph["closure"] == wire["dependencies"]
    assert graph["observed"][url("relay-e")] == [url("event")]
    assert graph["observed"][url("relay-m")] == [url("metric")]
    for kind, owner, relay, signal in [("metrics", "metric", "relay-m", metric),
                                      ("events", "event", "relay-e", event)]:
        candidate = native["candidates"][kind]["lab.shared"]
        row, receipt = candidate["row"], candidate["binding"]
        assert row["owner"] == receipt["selected_owner"] == url(owner)
        assert receipt["encounters"] == [{"via": url(relay), "original_owner": url(owner)}]
        assert receipt["symbol"] == {"kind": kind[:-1], "namespace": "base", "id": "lab.shared"}
        assert row["explicit_requirement"] == (
            {"requirement_level": signal["requirement_level"]} if "requirement_level" in signal else {})
        binding, = signal["attributes"]
        expected = catalog[binding["base"]]
        observed = row["payload"]["attributes"][expected["key"]]
        assert observed["examples"] == expected["examples"]
        assert observed["type"] == expected["type"]
        assert observed["provenance"] == {"source": url(owner)}
        assert observed["requirement_level"] == binding["requirement_level"]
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
