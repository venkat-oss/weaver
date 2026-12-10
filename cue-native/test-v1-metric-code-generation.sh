#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
cue=${CUE:-cue}
stock=${WEAVER:-weaver}
"$stock" --version | grep -Fx 'weaver 0.29.0' >/dev/null
semconv=${WEAVER_SEMCONV_V140:?provide a pinned OpenTelemetry Semantic Conventions v1.40.0 checkout}
test "$(git -C "$semconv" rev-parse HEAD)" = 7fe537301d17919af7d7eb65b32e9be35da2c497
test "$(git -C "$semconv" rev-parse 'HEAD^{tree}')" = 05a67b5cf42f44deeea293450ec12c0edc0d5706
(
    cd "$semconv/model"
    sha256sum -c --status <<'SHA'
25c14fb0b2f3389f8988f53b1e3dacaf2067261826165af73ec4af019b8b7def  cicd/metrics.yaml
78d49aad635b0838c005807314ecf85d8d32f665cba826824b114bf3198df197  cicd/registry.yaml
2821f855ea3bc28bb6851dd4e11e51956878d991e1c7c9c781cd0fb5a2eeaa68  error/registry.yaml
SHA
)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
printf '# isolated config\n' >"$tmp/config.toml"
mkdir "$tmp/model"
cp "$semconv/model/cicd/registry.yaml" "$tmp/model/cicd.yaml"
cp "$semconv/model/error/registry.yaml" "$tmp/model/error.yaml"
# Select exact, unchanged declaration values. The other three metric groups
# reference cicd.pipeline; stock V1→V2 itself cannot publish them without a
# surviving V2 entity named cicd.pipeline.
"$cue" export "$semconv/model/cicd/metrics.yaml" \
    -e '[for g in groups if g.id == "metric.cicd.worker.count" || g.id == "metric.cicd.system.errors" {g}]' \
    >"$tmp/selected.json"
python3 -c 'import json,sys; json.dump({"groups": json.load(sys.stdin)},sys.stdout)' \
    <"$tmp/selected.json" >"$tmp/model/metrics.yaml"
cat >"$tmp/model/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://legacy-metric.example/schemas/1.0.0
stability: development
YAML
cat >"$tmp/publication.cue" <<'CUE'
package registry
publication: {
    schema_url: "https://legacy-metric.example/schemas/1.0.0"
    stability: "development"
}
CUE
CUE="$cue" cue-native/import-mixed.sh --with-sources "$tmp/model/cicd.yaml" "$tmp/model/error.yaml" \
    "$tmp/model/metrics.yaml" >"$tmp/import.cue"
"$stock" --quiet --config "$tmp/config.toml" registry package -r "$tmp/model" --v2 --skip-policies \
    --resolved-registry-uri resolved.yaml -o "$tmp/stock"
CUE="$cue" cue-native/package.sh "$tmp/native" "$tmp/import.cue" "$tmp/publication.cue"

compare() {
    "$cue" import -f -p registry -l actual: "$1" -o "$tmp/actual.cue"
    "$cue" import -f -p registry -l expected: "$tmp/stock/resolved.yaml" -o "$tmp/expected.cue"
    "$cue" export cue-native/testdata/scalars/package-oracle.cue "$tmp/actual.cue" "$tmp/expected.cue" \
        -e parity >/dev/null
}
compare "$tmp/native/resolved.yaml"
if [ -n "${WEAVER_CLI:-}" ]; then
    "$WEAVER_CLI" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies \
        --diagnostic-format json --cue-file "$tmp/import.cue" --cue-file "$tmp/publication.cue" \
        --resolved-registry-uri resolved.yaml -o "$tmp/cli"
    compare "$tmp/cli/resolved.yaml"
fi
"$cue" export "$tmp/native/resolved.yaml" -e registry.metrics >"$tmp/metrics.json"
python3 - "$tmp/metrics.json" <<'PY'
import json
import sys

with open(sys.argv[1]) as f:
    metrics = {m["name"]: m for m in json.load(f)}
assert set(metrics) == {"cicd.worker.count", "cicd.system.errors"}, metrics
for row in metrics.values():
    assert row["annotations"] == {"code_generation": {"metric_value_type": "int"}}, row
assert metrics["cicd.system.errors"]["note"].startswith("Errors in pipeline run"), metrics
PY

# A derived control keeps the authentic histogram attribute bindings and type
# annotation, but deliberately drops only the unmet association.
"$cue" export "$semconv/model/cicd/metrics.yaml" --out yaml \
    -e '[for g in groups if g.id == "metric.cicd.pipeline.run.duration" {{for k,v in g if k != "entity_associations" {(k): v}}}]' \
    >"$tmp/double-selected.yaml"
sed -e '1i groups:' -e 's/^/  /' "$tmp/double-selected.yaml" >"$tmp/double.yaml"
CUE="$cue" cue-native/import-mixed.sh --with-sources "$tmp/model/cicd.yaml" "$tmp/model/error.yaml" \
    "$tmp/double.yaml" >"$tmp/double.cue"
"$cue" export cue-native/registry.cue "$tmp/double.cue" \
    -e 'resolvedRegistry.metrics["cicd.pipeline.run.duration"].annotations.code_generation.metric_value_type' \
    --out text | grep -Fx double >/dev/null

reject() {
    if CUE="$cue" cue-native/import-mixed.sh --with-sources "$tmp/model/cicd.yaml" "$tmp/model/error.yaml" "$1" \
        >"$tmp/refused.cue" 2>"$tmp/refused.err"; then
        printf 'unexpected import success: %s\n' "$1" >&2
        exit 1
    fi
    test ! -s "$tmp/refused.cue"
    test -s "$tmp/refused.err"
    if [ "$#" -eq 2 ]; then
        grep -F "$2" "$tmp/refused.err" >/dev/null || { cat "$tmp/refused.err" >&2; return 1; }
    fi
}
sed 's/metric_value_type: double/metric_value_type: decimal/' "$tmp/double.yaml" >"$tmp/decimal.yaml"
grep -F "metric_value_type: decimal" "$tmp/decimal.yaml" >/dev/null
reject "$tmp/decimal.yaml"
sed 's/metric_value_type: double/unknown_knob: double/' "$tmp/double.yaml" >"$tmp/unknown.yaml"
grep -F "unknown_knob: double" "$tmp/unknown.yaml" >/dev/null
reject "$tmp/unknown.yaml"
reject "$semconv/model/cicd/metrics.yaml" "unresolved entity association cicd.pipeline"

# Confirm stock's authentic complete metric file also refuses before it writes
# V2 artifacts, for an entity association and not for a code-generation type.
cp "$semconv/model/cicd/metrics.yaml" "$tmp/model/metrics.yaml"
if "$stock" --quiet --config "$tmp/config.toml" registry package --diagnostic-format json -r "$tmp/model" \
    --v2 --skip-policies --resolved-registry-uri resolved.yaml -o "$tmp/stock-refused" \
    >"$tmp/stock-refused.out" 2>"$tmp/stock-refused.err"; then
    printf 'stock unexpectedly published unresolved entity associations\n' >&2
    exit 1
fi
test ! -e "$tmp/stock-refused/resolved.yaml"
test ! -e "$tmp/stock-refused/manifest.yaml"
test ! -s "$tmp/stock-refused.out"
python3 - "$tmp/stock-refused.err" <<'PYERR'
import json
import sys

with open(sys.argv[1]) as f:
    diagnostic, = json.load(f)
errors = diagnostic["error"]["Resolver"]["CompoundError"]
associations = [error["UnresolvedEntityAssociation"] for error in errors]
assert {a["group_id"] for a in associations} == {
    "metric.cicd.pipeline.run.active",
    "metric.cicd.pipeline.run.duration",
    "metric.cicd.pipeline.run.errors",
}
assert all(a["entity_type"] == "cicd.pipeline" for a in associations), associations
PYERR

# The same typed namespace applies to V2 authoring. Refining one leaf must
# not drop a sibling namespace member, including an explicitly authored false.
cat >"$tmp/refinement.yaml" <<'YAML'
file_format: definition/2
metrics:
  - name: lab.value
    instrument: gauge
    unit: "1"
    brief: Value for the precedence control.
    stability: development
    annotations:
      code_generation: {exclude: false, metric_value_type: int}
metric_refinements:
  - id: metric.lab.refined
    ref: lab.value
    annotations:
      code_generation: {metric_value_type: double}
YAML
"$cue" export cue-native/registry.cue cue-native/import-v2.cue "$tmp/refinement.yaml" -l source: \
    -e 'resolvedRegistry.refinements.metrics["lab.refined"].resolved.annotations' >"$tmp/refined.json"
python3 - "$tmp/refined.json" <<'PY'
import json
import sys

with open(sys.argv[1]) as f:
    annotations = json.load(f)
assert annotations == {"code_generation": {"exclude": False, "metric_value_type": "double"}}, annotations
PY
