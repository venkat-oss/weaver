#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
module=$PWD/cue-native
fixture=${WEAVER_SEMCONV_V140:?pinned OpenTelemetry semantic-conventions v1.40.0 checkout required}
pin=7fe537301d17919af7d7eb65b32e9be35da2c497
cue=${CUE:-cue}
stock=${WEAVER:-weaver}
test "$("$stock" --version)" = 'weaver 0.29.0'
test "$(git -C "$fixture" rev-parse "$pin^{tree}")" = 05a67b5cf42f44deeea293450ec12c0edc0d5706
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

git -C "$fixture" archive "$pin" model/signalr/registry.yaml model/signalr/metrics.yaml >"$tmp/source.tar"
tar -xf "$tmp/source.tar" -C "$tmp"
(
    cd "$tmp"
    sha256sum -c <<'PINS'
842ee3d5dbf955af75692ff0d92eb2141d75dde3cb69d457fb05a894a9a321c9  model/signalr/registry.yaml
ca7fc129df8699d7737117465d4289d8b764ce58c67b2ddff384b2b1f7fc3aa1  model/signalr/metrics.yaml
PINS
)
registry="$tmp/model/signalr/registry.yaml"
metrics="$tmp/model/signalr/metrics.yaml"
printf '# Empty config.\n' >"$tmp/config.toml"
cat >"$tmp/model/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://signalr.example/schemas/1.0.0
stability: development
YAML
cat >"$tmp/publication.cue" <<'CUE'
package registry
publication: {schema_url: "https://signalr.example/schemas/1.0.0", stability: "development"}
CUE
"$stock" --quiet --config "$tmp/config.toml" registry package -r "$tmp/model" --v2 \
    --skip-policies --resolved-registry-uri resolved.yaml -o "$tmp/stock"
for name in registry metrics; do
    "$cue" export "$tmp/model/signalr/$name.yaml" >"$tmp/$name-source.json"
done

qualify() {
    lane=$1
    shift
    # Bound the two-file evaluator work, not an external download or stock CLI.
    CUE="$cue" timeout 30s "$module/import-mixed.sh" --with-sources "$@" >"$tmp/$lane.cue"
    "$cue" export "$tmp/$lane.cue" >"$tmp/$lane-authoring.json"
    if [ -n "${WEAVER_CLI:-}" ]; then
        "$WEAVER_CLI" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies \
            --diagnostic-format json --cue-file "$tmp/$lane.cue" --cue-file "$tmp/publication.cue" \
            --resolved-registry-uri resolved.yaml -o "$tmp/$lane"
    else
        CUE="$cue" "$module/package.sh" "$tmp/$lane" "$tmp/$lane.cue" "$tmp/publication.cue"
    fi
    for artifact in manifest resolved; do
        "$cue" export "$tmp/$lane/$artifact.yaml" >"$tmp/$lane-$artifact.json"
    done
}
for artifact in manifest resolved; do
    "$cue" export "$tmp/stock/$artifact.yaml" >"$tmp/stock-$artifact.json"
done
qualify providers-first "$registry" "$metrics"
qualify consumers-first "$metrics" "$registry"

python3 - "$tmp" <<'PY'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
def read(name):
    return json.loads((root / (name + ".json")).read_bytes())
def exact(name):
    return json.dumps(read(name), sort_keys=True)

for lane, order in (("providers-first", ["registry", "metrics"]),
                    ("consumers-first", ["metrics", "registry"])):
    for artifact in ("manifest", "resolved"):
        assert exact(lane + "-" + artifact) == exact("stock-" + artifact), (lane, artifact)
    authored = read(lane + "-authoring")
    assert set(authored) == {"registry", "mixedInputSources"}, authored.keys()
    assert authored["mixedInputSources"] == [
        {"path": str(root / "model/signalr" / (name + ".yaml")), "definition": read(name + "-source")}
        for name in order
    ], lane

stock = read("stock-resolved")
catalog = stock["attribute_catalog"]
assert len(catalog) == 2
assert {row["key"] for row in catalog} == {"signalr.connection.status", "signalr.transport"}
assert all(len(row["type"]["members"]) == 3 for row in catalog)
assert stock["registry"]["attribute_groups"] == []
assert {row["annotations"]["code_generation"]["metric_value_type"] for row in stock["registry"]["metrics"]} == {
    "int", "double",
}
assert [len(row["attributes"]) for row in stock["registry"]["metrics"]] == [2, 2]
assert all(attr["requirement_level"] == "recommended"
           for row in stock["registry"]["metrics"] for attr in row["attributes"])
assert all("requirement_level" not in attr for row in read("metrics-source")["groups"]
           for attr in row["attributes"])
PY

refuse() {
    expected=$1
    shift
    status=0
    CUE="$cue" timeout 30s "$module/import-mixed.sh" --with-sources "$@" >"$tmp/refusal" 2>"$tmp/refusal.err" || status=$?
    test "$status" -eq 1
    test ! -s "$tmp/refusal"
    grep -F "$expected" "$tmp/refusal.err" >/dev/null || { cat "$tmp/refusal.err" >&2; return 1; }
}
sed '/type: metric/a\    silently_discard: true' "$metrics" >"$tmp/bad-field.yaml"
refuse 'silently_discard: field not allowed' "$registry" "$tmp/bad-field.yaml"
sed 's/type: metric/type: unknown/' "$metrics" >"$tmp/bad-tag.yaml"
refuse 'conflicting values' "$registry" "$tmp/bad-tag.yaml"
refuse 'signalr.connection.status' "$metrics"
{ cat "$registry"; printf '\n---\n'; cat "$registry"; } >"$tmp/multiple.yaml"
refuse 'expected exactly one YAML document' "$tmp/multiple.yaml" "$metrics"

printf '%s\n' 'Pristine SignalR authoring matched stock wire and authored source in both orders within the import budget.'
