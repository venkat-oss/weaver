#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Actual stock/CUE package parity for three unmodified V1 semconv source files.
set -eu
cd "$(dirname "$0")/.."

fixture=${WEAVER_SEMCONV_V140:?pinned OpenTelemetry semantic-conventions v1.40.0 checkout required}
pin=7fe537301d17919af7d7eb65b32e9be35da2c497
cue=${CUE:-cue}
stock=${WEAVER:-weaver}
test "$("$stock" --version)" = 'weaver 0.29.0'
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

git -C "$fixture" archive "$pin" model/cicd/registry.yaml model/error/registry.yaml \
    model/cicd/spans.yaml >"$tmp/source.tar"
tar -xf "$tmp/source.tar" -C "$tmp"
(
    cd "$tmp"
    sha256sum -c <<'SHA'
78d49aad635b0838c005807314ecf85d8d32f665cba826824b114bf3198df197  model/cicd/registry.yaml
2821f855ea3bc28bb6851dd4e11e51956878d991e1c7c9c781cd0fb5a2eeaa68  model/error/registry.yaml
fbb5b9c162e18e7f75b892d8bed7eac7152a929fb240e51ccd0f2e2129e6ac55  model/cicd/spans.yaml
SHA
)

cicd="$tmp/model/cicd/registry.yaml"
errors="$tmp/model/error/registry.yaml"
spans="$tmp/model/cicd/spans.yaml"
printf '# Intentionally empty.\n' >"$tmp/config.toml"
cat >"$tmp/model/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://cicd.example/schemas/1.0.0
stability: development
YAML
cat >"$tmp/publication.cue" <<'CUE'
package registry
publication: {
    schema_url: "https://cicd.example/schemas/1.0.0"
    stability: "development"
}
CUE

"$stock" --quiet --config "$tmp/config.toml" registry package -r "$tmp/model" --v2 \
    --skip-policies --resolved-registry-uri resolved.yaml -o "$tmp/stock"
"$cue" export "$tmp/stock/resolved.yaml" >"$tmp/stock.json"

package_order() {
    order=$1
    shift
    CUE="$cue" cue-native/import-mixed.sh --with-sources "$@" >"$tmp/$order.cue"
    "$cue" export "$tmp/$order.cue" -e mixedInputSources >"$tmp/$order-sources.json"
    if [ -n "${WEAVER_CLI:-}" ]; then
        "$WEAVER_CLI" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies \
            --diagnostic-format json --cue-file "$tmp/$order.cue" --cue-file "$tmp/publication.cue" \
            --resolved-registry-uri resolved.yaml -o "$tmp/$order"
    else
        CUE="$cue" cue-native/package.sh "$tmp/$order" "$tmp/$order.cue" "$tmp/publication.cue"
    fi
    "$cue" export "$tmp/$order/resolved.yaml" >"$tmp/$order.json"
}
package_order providers-first "$cicd" "$errors" "$spans"
package_order consumer-first "$spans" "$errors" "$cicd"
for path in "$cicd" "$errors" "$spans"; do
    stem=$(basename "$(dirname "$path")")-$(basename "$path" .yaml)
    "$cue" export "$path" >"$tmp/$stem-source.json"
done

python3 - "$tmp" <<'PY'
import json
from pathlib import Path
import sys

root = Path(sys.argv[1])


def load(name):
    return json.loads((root / f"{name}.json").read_text())


stock = load("stock")
for lane, paths in [
    ("providers-first", ["cicd/registry", "error/registry", "cicd/spans"]),
    ("consumer-first", ["cicd/spans", "error/registry", "cicd/registry"]),
]:
    # Decode YAML; do not normalize away any field, provenance or list order.
    # Serializing also avoids Python treating booleans as equal to integers.
    assert json.dumps(load(lane), sort_keys=True) == json.dumps(stock, sort_keys=True), lane
    assert load(f"{lane}-sources") == [
        {"path": str(root / "model" / f"{path}.yaml"),
         "definition": load(f"{path.replace('/', '-')}-source")}
        for path in paths
    ], lane

assert stock["schema_url"] == "https://cicd.example/schemas/1.0.0"
registry = stock["registry"]
catalog = stock["attribute_catalog"]
assert len(registry["attributes"]) == len(catalog) == 17
assert not any(registry[kind] for kind in ("attribute_groups", "entities", "events", "metrics"))
server, task = registry["spans"]
assert (server["type"], server["kind"]) == ("cicd.pipeline.run.server", "server")
assert (task["type"], task["kind"]) == ("cicd.pipeline.task.internal", "internal")

bindings = {
    span["type"]: {catalog[row["base"]]["key"]: row for row in span["attributes"]}
    for span in (server, task)
}
server_bindings, task_bindings = (bindings[span["type"]] for span in (server, task))
action = server_bindings["cicd.pipeline.action.name"]
assert action["requirement_level"] == "opt_in"
assert [(row["id"], row["value"]) for row in catalog[action["base"]]["type"]["members"]] == [
    ("build", "BUILD"), ("run", "RUN"), ("sync", "SYNC"),
]
assert {key for key, binding in task_bindings.items() if binding.get("sampling_relevant") is True} == {
    "cicd.pipeline.task.name", "cicd.pipeline.task.run.id", "cicd.pipeline.task.run.url.full",
}
for span_bindings, signal in [(server_bindings, "pipeline"), (task_bindings, "task")]:
    assert span_bindings["error.type"]["requirement_level"] == {
        "conditionally_required": f"if the {signal} result is `failure` or `error`"
    }
PY

# Missing the untouched error provider must abort import before emitting CUE.
if CUE="$cue" cue-native/import-mixed.sh --with-sources "$cicd" "$spans" \
    >"$tmp/unresolved.cue" 2>"$tmp/unresolved.err"; then
    printf '%s\n' 'Missing error provider was accepted.' >&2
    exit 1
fi
test ! -s "$tmp/unresolved.cue"
for span in cicd.pipeline.run.server cicd.pipeline.task.internal; do
    grep -F "_declaredReferences.spans.\"$span\".\"error.type\"" "$tmp/unresolved.err" >/dev/null
done

printf '%s\n' 'Untouched V1 CICD spans match stock package in both source orders; missing provider emits no CUE.'
