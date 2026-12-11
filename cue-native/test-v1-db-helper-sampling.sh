#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
cd "$(dirname "$0")/.."
fixture=${WEAVER_SEMCONV_V140:?pinned OpenTelemetry semantic-conventions v1.40.0 checkout required}
pin=7fe537301d17919af7d7eb65b32e9be35da2c497
cue=${CUE:-cue}
stock=${WEAVER:-weaver}
test "$("$stock" --version)" = 'weaver 0.29.0'
test "$(git -C "$fixture" rev-parse "$pin^{tree}")" = 05a67b5cf42f44deeea293450ec12c0edc0d5706
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/input"
set -- model/db/spans.yaml model/db/common.yaml model/db/registry.yaml model/server/registry.yaml model/error/registry.yaml
git -C "$fixture" archive "$pin" "$@" >"$tmp/sources.tar"
tar -xf "$tmp/sources.tar" -C "$tmp"
for name do
    "$cue" export "$tmp/$name" >"$tmp/$name.json"
done

python3 - "$tmp" "$@" <<'PY'
import json
from pathlib import Path
import sys

root = Path(sys.argv[1])
def groups(path):
    return json.loads((root / (path + ".json")).read_bytes())["groups"]
wanted = {"span.db.sql.client", "span.db.mysql.client", "trace.db.common.query",
          "attributes.db.client.with_query", "attributes.db.client.minimal"}
rows = [g for path in sys.argv[2:4] for g in groups(path) if g["id"] in wanted]
assert len(rows) == len(wanted)
refs = {a["ref"] for row in rows for a in row.get("attributes", [])}
# Subset provider declarations only; no authored values are modified.
for path in sys.argv[4:]:
    for row in groups(path):
        attrs = [a for a in row.get("attributes", []) if a.get("id") in refs]
        if attrs:
            refs.difference_update(a["id"] for a in attrs)
            rows.append({**row, "attributes": attrs})
assert not refs, refs
(root / "input/model.yaml").write_text(json.dumps({"groups": rows}))
PY

printf '# Empty configuration.\n' >"$tmp/config.toml"
cat >"$tmp/input/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://example.test/db/1.0.0
stability: stable
YAML
cat >"$tmp/publication.cue" <<'CUE'
package registry
publication: {schema_url: "https://example.test/db/1.0.0", stability: "stable"}
CUE
"$stock" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies \
    -r "$tmp/input" --resolved-registry-uri resolved.yaml -o "$tmp/stock"

export GOMAXPROCS=${GOMAXPROCS:-2}
export GOMEMLIMIT=${GOMEMLIMIT:-3000MiB}
CUE="$cue" timeout 120s cue-native/import-mixed.sh --with-sources "$tmp/input/model.yaml" >"$tmp/native.cue"
if [ -n "${WEAVER_CLI:-}" ]; then
    timeout 180s "$WEAVER_CLI" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies \
        --diagnostic-format json --cue-file "$tmp/native.cue" --cue-file "$tmp/publication.cue" \
        --resolved-registry-uri resolved.yaml -o "$tmp/native"
else
    CUE="$cue" timeout 180s cue-native/package.sh "$tmp/native" "$tmp/native.cue" "$tmp/publication.cue"
fi
"$cue" export "$tmp/native.cue" -e mixedInputSources >"$tmp/sidecar.json"
for lane in stock native; do
    "$stock" --quiet --config "$tmp/config.toml" registry stats -r "$tmp/$lane" --v2 \
        --format json >"$tmp/$lane-stats.json"
    for artifact in resolved manifest; do
        "$cue" export "$tmp/$lane/$artifact.yaml" >"$tmp/$lane-$artifact.json"
    done
done
python3 - "$tmp" <<'PY'
import json
from pathlib import Path
import sys

root = Path(sys.argv[1])
def read(name):
    return json.loads((root / name).read_bytes())

# Stock statistics use HashMaps; JSON object key order is not semantic.
assert read("stock-stats.json") == read("native-stats.json")

def normalize(pkg):
    rows = pkg["attribute_catalog"]
    order = sorted(range(len(rows)), key=lambda i: json.dumps(rows[i], sort_keys=True))
    remap = {old: new for new, old in enumerate(order)}
    def replace(v):
        if isinstance(v, dict):
            return {k: remap[x] if k == "base" else replace(x) for k, x in v.items()}
        if isinstance(v, list):
            return [replace(x) for x in v]
        return v
    result = replace(pkg)
    result["attribute_catalog"] = [rows[i] for i in order]
    result["registry"]["attributes"] = [remap[i] for i in pkg["registry"]["attributes"]]
    return result

assert read("sidecar.json") == [
    {"path": str(root / "input/model.yaml"), "definition": read("input/model.yaml")}
]
assert read("stock-manifest.json") == read("native-manifest.json")
native = read("native-resolved.json")
assert json.dumps(normalize(read("stock-resolved.json")), sort_keys=True) == json.dumps(normalize(native), sort_keys=True)
assert len(native["attribute_catalog"]) == 21 and not native["registry"]["attribute_groups"]
base, = native["registry"]["spans"]
assert base["type"] == "db.sql.client"
refinements = {s["id"]: s for s in native["refinements"]["spans"]}
assert set(refinements) == {"db.sql.client", "db.mysql.client"}
child = refinements["db.mysql.client"]
assert child["type"] == base["type"] and "mysql" in child["note"]
assert all(len(row["attributes"]) == 13 for row in (base, *refinements.values()))
def sampled(row):
    return {native["attribute_catalog"][a["base"]]["key"] for a in row["attributes"] if a.get("sampling_relevant")}
assert sampled(base) == {"db.query.text", "db.query.summary", "server.address", "server.port"}
assert sampled(child) == sampled(base) | {"db.namespace"}
PY

# Scope the flag to native span use, not to a metric or the group itself.
cat >"$tmp/control.yaml" <<'YAML'
groups:
  - id: registry.lab
    type: attribute_group
    brief: Definition.
    attributes:
      - id: lab.a
        type: int
        stability: stable
        brief: Definition.
  - id: group.root
    type: attribute_group
    brief: Root group.
    attributes:
      - ref: lab.a
        sampling_relevant: true
  - id: group.child
    type: attribute_group
    brief: Child group.
    extends: group.root
    attributes:
      - ref: lab.a
        sampling_relevant: false
  - id: span.lab.control
    type: span
    span_kind: client
    brief: Control.
    stability: stable
    extends: group.child
  - id: metric.lab.events
    type: metric
    stability: stable
    metric_name: lab.events
    instrument: counter
    unit: "{event}"
    brief: Control counter.
    extends: group.child
YAML
CUE="$cue" timeout 20s cue-native/import-mixed.sh --with-sources "$tmp/control.yaml" >"$tmp/control.cue"
"$cue" export cue-native/registry.cue "$tmp/control.cue" -e resolvedRegistry >"$tmp/control.json"
python3 - "$tmp/control.json" <<'PYCONTROL'
import json
from pathlib import Path
import sys
model = json.loads(Path(sys.argv[1]).read_bytes())
assert model["spans"]["lab.control"]["attributes"]["lab.a"]["sampling_relevant"] is False
assert "sampling_relevant" not in model["metrics"]["lab.events"]["attributes"]["lab.a"]
assert "sampling_relevant" not in model["attribute_groups"]["group.child"]["attributes"]["lab.a"]
PYCONTROL

cat >"$tmp/forged.cue" <<'CUE'
package registry
registry: legacy_helper_sampling: "group.child": "lab.unbound": true
CUE
if "$cue" export cue-native/registry.cue "$tmp/control.cue" "$tmp/forged.cue" -e resolvedRegistry >"$tmp/refused.json" 2>"$tmp/refused.err"; then
    echo 'unbound V1 private helper sampling metadata was accepted' >&2
    exit 1
fi
test ! -s "$tmp/refused.json"
grep -F 'lab.unbound' "$tmp/refused.err" >/dev/null

printf '%s\n' 'Real DB V1 helper sampling and MySQL refinement match indexed stock wire and stock readback.'
