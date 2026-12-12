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
export GOMAXPROCS=${GOMAXPROCS:-2}
export GOMEMLIMIT=${GOMEMLIMIT:-3000MiB}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/authored"
set -- model/gen-ai/spans.yaml model/gen-ai/registry.yaml model/aws/registry.yaml \
    model/server/registry.yaml model/error/registry.yaml
git -C "$fixture" archive "$pin" "$@" >"$tmp/source.tar"
tar -xf "$tmp/source.tar" -C "$tmp"
for name do
    "$cue" export "$tmp/$name" >"$tmp/$name.json"
done
# Select unchanged authored values, not stock-resolved data. Provider group
# member lists are narrowed to the definitions reachable from this slice.
python3 - "$tmp" "$@" <<'PY'
import json
from pathlib import Path
import sys

root = Path(sys.argv[1])
def groups(name):
    return json.loads((root / (name + ".json")).read_bytes())["groups"]

selected = {
    "attributes.gen_ai.common.client",
    "attributes.gen_ai.inference.client",
    "span.gen_ai.inference.client",
    "span.aws.bedrock.client",
    "span.anthropic.inference.client",
}
chosen = [g for g in groups(sys.argv[2]) if g["id"] in selected]
assert len(chosen) == len(selected)
refs = {a["ref"] for g in chosen for a in g.get("attributes", [])}
for name in sys.argv[3:]:
    for g in groups(name):
        needed = [a for a in g.get("attributes", []) if a.get("id") in refs]
        if needed:
            refs.difference_update(a["id"] for a in needed)
            chosen.append({**g, "attributes": needed})
assert not refs, refs
extra = {"id": "lab.dormant", "type": "int", "stability": "development",
         "brief": "An intentionally unbound attribute."}
chosen.append({"id": "registry.dormant", "type": "attribute_group",
               "brief": "Additional test definitions.", "attributes": [extra]})
def write(path):
    (root / path).write_text(json.dumps({"groups": chosen}))
write("authored/source.yaml")
member = {"id": "duplicate", "value": "one", "stability": "development",
          "brief": "A dormant member."}
extra["type"] = {"members": [member, {**member, "value": "two"}]}
write("invalid.yaml")
PY
printf '# Empty configuration.\n' >"$tmp/config.toml"
cat >"$tmp/authored/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://example.test/genai/1.0.0
stability: stable
YAML
cat >"$tmp/publication.cue" <<'CUE'
package registry
publication: {schema_url: "https://example.test/genai/1.0.0", stability: "stable"}
CUE
"$stock" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies \
    -r "$tmp/authored" --resolved-registry-uri resolved.yaml -o "$tmp/stock"
build_package() {
    if [ -n "${WEAVER_CLI:-}" ]; then
        timeout "${3:-180s}" "$WEAVER_CLI" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies \
            --diagnostic-format json --cue-file "$1" --cue-file "$tmp/publication.cue" \
            --resolved-registry-uri resolved.yaml -o "$2"
    else
        CUE="$cue" timeout 180s cue-native/package.sh "$2" "$1" "$tmp/publication.cue"
    fi
}
# Import's full authored snapshot and canonical vet run before any publication.
CUE="$cue" timeout 120s cue-native/import-mixed.sh --with-sources "$tmp/authored/source.yaml" >"$tmp/native.cue"
"$cue" export "$tmp/native.cue" -e mixedInputSources >"$tmp/sidecar.json"
# The real GenAI registry needs headroom for the selector, whole-model
# vet and fused publication under the release runner's bounded Go heap.
# Keep the original watchdog on every import, refusal and pure-shell path.
build_package "$tmp/native.cue" "$tmp/native" 240s
for implementation in stock native; do
    for artifact in manifest resolved; do
        "$cue" export "$tmp/$implementation/$artifact.yaml" >"$tmp/$implementation-$artifact.json"
    done
done

python3 - "$tmp" <<'PY'
import json
from pathlib import Path
import sys

root = Path(sys.argv[1])
def read(name):
    return json.loads((root / name).read_bytes())
assert read("sidecar.json") == [
    {"path": str(root / "authored/source.yaml"), "definition": read("authored/source.yaml")}
]
assert read("stock-manifest.json") == read("native-manifest.json")

def normalize(package):
    # Stock and native can order physical catalog rows differently. Compare
    # complete rows and remap every index by its exact row before comparison.
    rows = package["attribute_catalog"]
    order = sorted(range(len(rows)), key=lambda i: json.dumps(rows[i], sort_keys=True))
    remap = {original: new for new, original in enumerate(order)}
    def replace(value):
        if isinstance(value, dict):
            return {k: remap[v] if k == "base" else replace(v) for k, v in value.items()}
        if isinstance(value, list):
            return [replace(v) for v in value]
        return value
    result = replace(package)
    result["attribute_catalog"] = [rows[i] for i in order]
    result["registry"]["attributes"] = [remap[i] for i in package["registry"]["attributes"]]
    return result

native = read("native-resolved.json")
assert normalize(read("stock-resolved.json")) == normalize(native)
base = {s["type"]: s for s in native["registry"]["spans"]}
assert set(base) == {"gen_ai.inference.client", "anthropic.inference.client"}
assert len(base["gen_ai.inference.client"]["attributes"]) == 28
assert len(base["anthropic.inference.client"]["attributes"]) == 26
bedrock, = (s for s in native["refinements"]["spans"] if s["id"] == "aws.bedrock.client")
assert bedrock["type"] == "gen_ai.inference.client"
assert len(bedrock["attributes"]) == 30 and bedrock["name"] == {}
assert sum(a.get("sampling_relevant", False) for a in bedrock["attributes"]) == 5
assert any(a["key"] == "lab.dormant" for a in native["attribute_catalog"])
PY

sha256sum "$tmp/native/"*.yaml >"$tmp/before.sha"
refuse_package() {
    output=$1
    status=0
    ( CUE="$cue" timeout 120s cue-native/import-mixed.sh --with-sources "$tmp/invalid.yaml" \
        >"$tmp/invalid.cue" && build_package "$tmp/invalid.cue" "$output" ) \
        >"$tmp/invalid.stdout" 2>"$tmp/invalid.err" || status=$?
    test "$status" -eq 1
    test ! -s "$tmp/invalid.cue"
    test ! -s "$tmp/invalid.stdout"
    grep -E 'duplicate|unique' "$tmp/invalid.err" >/dev/null || { cat "$tmp/invalid.err" >&2; return 1; }
}
refuse_package "$tmp/refused"
test ! -e "$tmp/refused"
refuse_package "$tmp/native"
# Independently exercise the package adapter's canonical boundary: a dormant
# invalid declaration must also fail when supplied alongside the valid
# materialized input, not only when the V1 importer is the first entry point.
cp "$tmp/native.cue" "$tmp/canonical-invalid.cue"
cat >>"$tmp/canonical-invalid.cue" <<'CUE'
registry: attributes: "lab.invalid_enum": {
    brief: "This unused attribute has invalid member identities."
    stability: "development"
    type: members: [
        {id: "duplicate", value: "one", stability: "development"},
        {id: "duplicate", value: "two", stability: "development"},
    ]
}
CUE
for output in "$tmp/canonical-refused" "$tmp/native"; do
    status=0
    build_package "$tmp/canonical-invalid.cue" "$output" >"$tmp/canonical.stdout" 2>"$tmp/canonical.err" || status=$?
    test "$status" -eq 1
    test ! -s "$tmp/canonical.stdout"
    grep -Ei 'duplicate|unique' "$tmp/canonical.err" >/dev/null || { cat "$tmp/canonical.err" >&2; exit 1; }
done
test ! -e "$tmp/canonical-refused"
sha256sum -c "$tmp/before.sha"
for implementation in stock native; do
    "$stock" --quiet --config "$tmp/config.toml" registry stats --v2 --format json \
        -r "$tmp/$implementation" >"$tmp/$implementation-stats.json"
done
# Stock records stability counts in a HashMap, so JSON object keys may differ
# in order even between two stock readbacks. Compare every parsed value and
# keep all array order, numeric values, and fields in the comparison.
python3 - "$tmp" <<'PYSTATS'
import json
from pathlib import Path
import sys

root = Path(sys.argv[1])
stock = json.loads((root / "stock-stats.json").read_bytes())
native = json.loads((root / "native-stats.json").read_bytes())
assert stock == native
PYSTATS
printf '%s\n' 'Selected real GenAI/Bedrock V1 definitions match complete decoded stock wire; dormant duplicate enum refused before publication.'
