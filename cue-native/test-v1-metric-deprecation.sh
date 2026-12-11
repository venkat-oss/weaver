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
mkdir "$tmp/control" "$tmp/pristine"
printf '# Empty configuration.\n' >"$tmp/config.toml"
cat >"$tmp/control/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://example.test/otel-deprecated/1.0.0
stability: development
YAML
cp "$tmp/control/manifest.yaml" "$tmp/pristine/manifest.yaml"
cat >"$tmp/publication.cue" <<'CUE'
package registry
publication: {schema_url: "https://example.test/otel-deprecated/1.0.0", stability: "development"}
CUE
export GOMAXPROCS=${GOMAXPROCS:-2}
export GOMEMLIMIT=${GOMEMLIMIT:-3000MiB}

package_stock() {
    "$stock" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies \
        -r "$1" --resolved-registry-uri resolved.yaml -o "$2"
}
package_native() {
    native=$1
    shift
    CUE="$cue" timeout 120s cue-native/import-mixed.sh --with-sources "$@" >"$native.cue"
    if [ -n "${WEAVER_CLI:-}" ]; then
        timeout 180s "$WEAVER_CLI" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies \
            --diagnostic-format json --cue-file "$native.cue" --cue-file "$tmp/publication.cue" \
            --resolved-registry-uri resolved.yaml -o "$native"
    else
        CUE="$cue" timeout 180s cue-native/package.sh "$native" "$native.cue" "$tmp/publication.cue"
    fi
}
compare() {
    stock_output=$1
    native_output=$2
    shift 2
    for directory in "$stock_output" "$native_output"; do
        for doc in resolved manifest; do
            "$cue" export "$directory/$doc.yaml" >"$directory-$doc.json"
        done
    done
    "$cue" export "$native_output.cue" -e mixedInputSources >"$native_output-sources.json"
    for origin do
        "$cue" export "$origin" >"$origin.json"
    done
    python3 - "$stock_output" "$native_output" "$@" <<'PY'
import json
from pathlib import Path
import sys

def read(path):
    return json.loads(Path(path).read_bytes())

def normalize(pkg):
    rows = pkg["attribute_catalog"]
    order = sorted(range(len(rows)), key=lambda i: json.dumps(rows[i], sort_keys=True))
    remap = {old: new for new, old in enumerate(order)}
    def replace(value):
        if isinstance(value, dict):
            return {k: remap[v] if k == "base" else replace(v) for k, v in value.items()}
        if isinstance(value, list):
            return [replace(v) for v in value]
        return value
    result = replace(pkg)
    result["attribute_catalog"] = [rows[i] for i in order]
    result["registry"]["attributes"] = [remap[i] for i in pkg["registry"]["attributes"]]
    return result

stock, native, *paths = sys.argv[1:]
assert read(native + "-sources.json") == [
    {"path": origin, "definition": read(origin + ".json")} for origin in paths
]
assert read(stock + "-manifest.json") == read(native + "-manifest.json")
assert (json.dumps(normalize(read(stock + "-resolved.json")), sort_keys=True)
        == json.dumps(normalize(read(native + "-resolved.json")), sort_keys=True))
PY
}

cat >"$tmp/controls.py" <<'PY'
import json
from pathlib import Path
import sys

root = Path(sys.argv[1])
groups = []
notes = [
    {"reason": "renamed", "renamed_to": "lab.active"},
    {"reason": "renamed", "renamed_to": "lab.active", "note": ""},
    {"reason": "renamed", "renamed_to": "lab.active", "note": "Authored replacement."},
    {"reason": "obsoleted"},
    {"reason": "obsoleted", "note": ""},
    {"reason": "uncategorized"},
    {"reason": "uncategorized", "note": ""},
]
for index, deprecation in enumerate(notes):
    groups.append({"id": f"metric.lab.source{index}", "type": "metric",
                   "metric_name": f"lab.old{index}", "instrument": "counter",
                   "unit": "1", "stability": "development", "brief": "Old sample.",
                   "deprecated": deprecation})
# The semantic name, not this distinct raw V1 ID, is the rename target.
groups.append({"id": "metric.lab.aa_target_source", "type": "metric",
               "metric_name": "lab.active", "instrument": "counter",
               "unit": "1", "stability": "development", "brief": "Active sample."})
(root / "control/model.yaml").write_text(json.dumps({"groups": groups}))
(root / "dangling.yaml").write_text(json.dumps({"groups": groups[:1]}))
(root / "text.yaml").write_text(json.dumps({"groups": [
    {**groups[0], "deprecated": "An unsupported historical string."}
]}))
PY
python3 "$tmp/controls.py" "$tmp"

package_stock "$tmp/control" "$tmp/control-stock"
package_native "$tmp/control-native" "$tmp/control/model.yaml"
compare "$tmp/control-stock" "$tmp/control-native" "$tmp/control/model.yaml"
python3 - "$tmp/control-native-resolved.json" <<'PY'
import json
from pathlib import Path
import sys
model = json.loads(Path(sys.argv[1]).read_bytes())
rows = {m["name"]: m.get("deprecated") for m in model["registry"]["metrics"]}
assert rows == {m["name"]: m.get("deprecated") for m in model["refinements"]["metrics"]}
assert rows["lab.active"] is None
assert [rows[f"lab.old{i}"]["note"] for i in range(7)] == [
    "Replaced by `lab.active`.", "", "Authored replacement.", "Obsoleted.", "",
    "Uncategorized.", "",
]
PY

sha256sum "$tmp/control-native/"*.yaml >"$tmp/before.sha"
refuse() {
    status=0
    ( CUE="$cue" timeout 30s cue-native/import-mixed.sh --with-sources "$1" >"$tmp/refused.cue" &&
        package_native "$2" "$1" ) >"$tmp/refused.stdout" 2>"$tmp/refused.err" || status=$?
    test "$status" -eq 1
    test ! -s "$tmp/refused.cue"
    test ! -s "$tmp/refused.stdout"
    grep -F "$3" "$tmp/refused.err" >/dev/null || { cat "$tmp/refused.err" >&2; return 1; }
}
refuse "$tmp/dangling.yaml" "$tmp/refused-dir" 'lab.active'
test ! -e "$tmp/refused-dir"
refuse "$tmp/text.yaml" "$tmp/control-native" 'deprecated'
sha256sum -c "$tmp/before.sha"

# Controls can be exercised without running the larger pristine model.
if [ "${1:-}" = --controls-only ]; then
    printf '%s\n' 'Structured V1 metric deprecation controls passed.'
    exit 0
fi

set -- otel/deprecated/metrics-deprecated.yaml otel/metrics.yaml otel/registry.yaml error/registry.yaml \
    server/registry.yaml rpc/registry.yaml http/registry.yaml
for name do
    stem=$(printf '%s\n' "$name" | tr '/' '-')
    git -C "$fixture" show "$pin:model/$name" >"$tmp/pristine/$stem"
done
printf '%s  %s\n' f7c91efab413e6300ac42cc4abefa41cf0f4a27e33fe961b571f86110ba45a41 \
    "$tmp/pristine/otel-deprecated-metrics-deprecated.yaml" | sha256sum -c -
set -- "$tmp/pristine/otel-deprecated-metrics-deprecated.yaml" "$tmp/pristine/otel-metrics.yaml" \
    "$tmp/pristine/otel-registry.yaml" "$tmp/pristine/error-registry.yaml" "$tmp/pristine/server-registry.yaml" \
    "$tmp/pristine/rpc-registry.yaml" "$tmp/pristine/http-registry.yaml"
package_stock "$tmp/pristine" "$tmp/stock"
package_native "$tmp/native" "$@"
compare "$tmp/stock" "$tmp/native" "$@"
for directory in "$tmp/stock" "$tmp/native"; do
    "$stock" --quiet --config "$tmp/config.toml" registry stats -r "$directory" --v2 \
        --format json >"$directory-stats.json"
done
python3 - "$tmp" <<'PY'
import json
from pathlib import Path
import sys
work = Path(sys.argv[1])
def read(name):
    return json.loads((work / name).read_bytes())
def normalized_stats(name):
    stats = read(name)
    metric_names = stats["registry"]["metrics"]["metric_names"]
    # Stock declares this one array as HashSet<String>. Its iteration
    # order is not part of the report; uniqueness and every name are.
    assert len(metric_names) == len(set(metric_names)) == 23
    stats["registry"]["metrics"]["metric_names"] = sorted(metric_names)
    return stats
assert normalized_stats("stock-stats.json") == normalized_stats("native-stats.json")
model = read("native-resolved.json")
assert len(model["attribute_catalog"]) == 37
scalar, = (row["examples"] for row in model["attribute_catalog"]
           if row["key"] == "http.request.body.size")
assert type(scalar) is int and scalar == 3495
rows = {m["name"]: m for m in model["registry"]["metrics"]}
assert len(rows) == 23
reasons = [m["deprecated"]["reason"] for m in rows.values() if "deprecated" in m]
assert sorted(reasons) == ["obsoleted"] * 2 + ["renamed"] * 4
assert all(m["deprecated"]["renamed_to"] in rows for m in rows.values()
           if m.get("deprecated", {}).get("reason") == "renamed")
PY
printf '%s\n' 'Pristine V1 OTel metric deprecation packages match pinned stock and authored source.'
