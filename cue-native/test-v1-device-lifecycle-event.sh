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
mkdir "$tmp/device" "$tmp/browser"
printf '# Empty configuration.\n' >"$tmp/config.toml"
cat >"$tmp/device/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://example.test/device/1.0.0
stability: development
YAML
cp "$tmp/device/manifest.yaml" "$tmp/browser/manifest.yaml"
cat >"$tmp/publication.cue" <<'CUE'
package registry
publication: {schema_url: "https://example.test/device/1.0.0", stability: "development"}
CUE
for file in device/events.yaml android/registry.yaml ios/registry.yaml; do
    name=$(printf '%s\n' "$file" | tr / -)
    git -C "$fixture" show "$pin:model/$file" >"$tmp/device/$name"
done
git -C "$fixture" show "$pin:model/browser/events.yaml" >"$tmp/browser/model.yaml"
event="$tmp/device/device-events.yaml"
android="$tmp/device/android-registry.yaml"
ios="$tmp/device/ios-registry.yaml"
package_stock() {
    "$stock" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies \
        --diagnostic-format json -r "$1" --resolved-registry-uri resolved.yaml -o "$2"
}
package_stock "$tmp/device" "$tmp/stock"
CUE="$cue" timeout 25s cue-native/import-mixed.sh --with-sources "$event" "$android" "$ios" >"$tmp/native.cue"
if [ -n "${WEAVER_CLI:-}" ]; then
    "$WEAVER_CLI" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies \
        --diagnostic-format json --cue-file "$tmp/native.cue" --cue-file "$tmp/publication.cue" \
        --resolved-registry-uri resolved.yaml -o "$tmp/native"
else
    CUE="$cue" cue-native/package.sh "$tmp/native" "$tmp/native.cue" "$tmp/publication.cue"
fi
for lane in stock native; do
    for doc in manifest resolved; do
        "$cue" export "$tmp/$lane/$doc.yaml" >"$tmp/$lane-$doc.json"
    done
    "$stock" --quiet --config "$tmp/config.toml" registry stats -r "$tmp/$lane" --v2 \
        --format json >"$tmp/$lane-stats.json"
done
cmp "$tmp/stock-stats.json" "$tmp/native-stats.json"
for source in "$event" "$android" "$ios"; do
    "$cue" export "$source" >"$source.json"
done
"$cue" export "$tmp/native.cue" -e mixedInputSources >"$tmp/sidecar.json"
python3 - "$tmp" "$event" "$android" "$ios" <<'PY'
import json
from pathlib import Path
import sys
root = Path(sys.argv[1])
read = lambda name: json.loads((root / name).read_bytes())
for doc in ("manifest", "resolved"):
    assert json.dumps(read(f"stock-{doc}.json"), sort_keys=True) == json.dumps(
        read(f"native-{doc}.json"), sort_keys=True
    )
assert read("sidecar.json") == [
    {"path": path, "definition": read(path + ".json")} for path in sys.argv[2:]
]
wire = read("native-resolved.json")
event, = wire["registry"]["events"]
self_refinement, = wire["refinements"]["events"]
assert self_refinement.pop("id") == "device.app.lifecycle" and event == self_refinement
catalog = wire["attribute_catalog"]
assert event["name"] == "device.app.lifecycle" and "MUST NOT be used together" in event["note"]
for lookup, platform in zip(event["attributes"], ["android", "ios"], strict=True):
    base = catalog[lookup["base"]]
    assert base["key"] == platform + ".app.state"
    assert lookup["requirement_level"] == {"conditionally_required": f"if and only if `os.name` is `{platform}`"}
    assert len(base["type"]["members"]) >= 3
PY

# Source-only body semantics are not an existing resolved/2.0 field.
"$stock" --quiet --config "$tmp/config.toml" registry resolve -r "$tmp/browser" --v2=false \
    --skip-policies --format json >"$tmp/browser-v1.json"
package_stock "$tmp/browser" "$tmp/browser-stock"
# Distinct typed V1 bodies can erase to the same supported published bytes.
mkdir "$tmp/browser-other"
cp "$tmp/browser/manifest.yaml" "$tmp/browser-other/manifest.yaml"
sed 's/examples: \[0\.2\]/examples: [0.3]/' "$tmp/browser/model.yaml" >"$tmp/browser-other/model.yaml"
package_stock "$tmp/browser-other" "$tmp/browser-other-stock"
cmp "$tmp/browser-stock/manifest.yaml" "$tmp/browser-other-stock/manifest.yaml"
cmp "$tmp/browser-stock/resolved.yaml" "$tmp/browser-other-stock/resolved.yaml"
"$stock" --quiet --config "$tmp/config.toml" registry resolve -r "$tmp/browser-other" --v2=false \
    --skip-policies --format json >"$tmp/browser-other-v1.json"
"$cue" export "$tmp/browser-stock/resolved.yaml" >"$tmp/browser-v2.json"
"$cue" export "$tmp/browser/model.yaml" >"$tmp/browser-authored.json"
mkdir "$tmp/body-in-wire"
cp "$tmp/browser-stock/manifest.yaml" "$tmp/body-in-wire/manifest.yaml"
python3 - "$tmp" <<'PY'
import json
from pathlib import Path
import sys
root = Path(sys.argv[1])
read = lambda name: json.loads((root / name).read_bytes())
group, = read("browser-v1.json")["groups"]
assert group["body"]["type"] == "map"
assert [field["id"] for field in group["body"]["fields"]] == ["name", "value", "delta", "id"]
other, = read("browser-other-v1.json")["groups"]
for event, expected in [(group, [0.2]), (other, [0.3])]:
    delta, = (field for field in event["body"]["fields"] if field["id"] == "delta")
    assert delta["type"] == "double" and delta["examples"] == expected
assert group["body"] != other["body"]
wire = read("browser-v2.json")
assert all("body" not in r for lane in ("registry", "refinements") for r in wire[lane]["events"])
wire["registry"]["events"][0]["body"] = read("browser-authored.json")["groups"][0]["body"]
(root / "body-in-wire/resolved.yaml").write_text(json.dumps(wire))
PY
if "$stock" --quiet --config "$tmp/config.toml" registry stats -r "$tmp/body-in-wire" \
    --v2 --format json >"$tmp/body-wire.stdout" 2>"$tmp/body-wire.stderr"; then
    echo 'Unexpected stock acceptance of event body in resolved/2.0' >&2
    exit 1
fi
test ! -s "$tmp/body-wire.stdout"
grep -F 'unknown field `body`' "$tmp/body-wire.stderr" >/dev/null
if CUE="$cue" timeout 25s cue-native/import-mixed.sh --with-sources "$tmp/browser/model.yaml" \
    >"$tmp/body-cue.stdout" 2>"$tmp/body-cue.stderr"; then
    echo 'Unexpected body-bearing source import through the strict published lane' >&2
    exit 1
fi
test ! -s "$tmp/body-cue.stdout"
grep -Ei 'body: field not allowed|body[^:]*cannot[^:]*[Ll]oss|body[^:]*not representable' "$tmp/body-cue.stderr" >/dev/null
printf '%s\n' 'Pristine V1 mobile lifecycle package matches stock; event bodies are not representable in resolved/2.0.'
