#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
cd "$(dirname "$0")/.."
cue=${CUE:-cue}
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
fixture=cue-native/testdata/legacy-mixed-signals
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"$stock" --version | grep -Fx 'weaver 0.29.0' >/dev/null
for lane in mixed modern; do
    mkdir "$tmp/$lane"
    cp "$fixture/modern.yaml" "$tmp/$lane/modern.yaml"
    cat >"$tmp/$lane/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://mixed.example/schemas/1.0.0
stability: development
YAML
done
cp "$fixture/legacy.yaml" "$tmp/mixed/other.yaml"
cp "$fixture/converted.yaml" "$tmp/modern/other.yaml"
cat >"$tmp/publication.cue" <<'CUE'
package registry

publication: {schema_url: "https://mixed.example/schemas/1.0.0", stability: "development"}
CUE
printf '# No overrides.\n' >"$tmp/config.toml"
run_package() {
    bin=$1
    output=$2
    shift 2
    "$bin" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies \
        --diagnostic-format json --diagnostic-stdout --resolved-registry-uri resolved.yaml \
        -o "$output" "$@" >"$output.diag"
}
parity() {
    "$cue" import -f -p registry -l actual: "$1/resolved.yaml" -o "$tmp/actual.cue"
    "$cue" import -f -p registry -l expected: "$2/resolved.yaml" -o "$tmp/expected.cue"
    "$cue" export cue-native/testdata/scalars/package-oracle.cue "$tmp/actual.cue" "$tmp/expected.cue" -e parity >/dev/null
}
mixed_import() {
    CUE="$cue" cue-native/import-mixed.sh "$@"
}
mixed_import --with-sources "$tmp/mixed/other.yaml" "$tmp/mixed/modern.yaml" >"$tmp/registry.cue"
"$cue" export cue-native/registry.cue "$tmp/registry.cue" -e resolvedRegistry >"$tmp/canonical.json"
"$cue" export "$tmp/registry.cue" -e mixedInputSources >"$tmp/source.json"
run_package "$native" "$tmp/native-package" --cue-file "$tmp/registry.cue" --cue-file "$tmp/publication.cue"
for lane in mixed modern; do
    run_package "$stock" "$tmp/$lane-package" -r "$tmp/$lane"
    parity "$tmp/native-package" "$tmp/$lane-package"
done
for parent in mixed native; do
    mkdir "$tmp/$parent-consumer"
    cp "$fixture/consumer.yaml" "$tmp/$parent-consumer/model.yaml"
    cat >"$tmp/$parent-consumer/manifest.yaml" <<YAML
file_format: definition_manifest/2.0
schema_url: https://consumer.example/schemas/1.0.0
dependencies:
  - schema_url: https://mixed.example/schemas/1.0.0
    registry_path: '$tmp/$parent-package'
YAML
    run_package "$stock" "$tmp/$parent-readback" -r "$tmp/$parent-consumer"
done
parity "$tmp/native-readback" "$tmp/mixed-readback"
"$cue" export "$tmp/native-readback/resolved.yaml" >"$tmp/downstream.json"

# Stock accepts these ambiguous programs with diagnostics and two wire rows;
# a canonical by-kind map cannot represent both, so the native lane refuses.
for kind in span event; do
    cp -R "$tmp/mixed" "$tmp/collision-$kind"
done
sed 's/id: span.lab.legacy/id: span.lab.dupe/' "$tmp/mixed/other.yaml" >"$tmp/collision-span/other.yaml"
cat >>"$tmp/collision-span/other.yaml" <<'YAML'
  - id: lab.dupe
    type: span
    span_kind: server
    brief: Same canonical span ID.
    stability: stable
    attributes:
      - ref: lab.old
        requirement_level: recommended
YAML
cat >>"$tmp/collision-event/modern.yaml" <<'YAML'
  - name: lab.finished
    brief: Same canonical event name.
    stability: stable
    attributes:
      - ref: lab.old
        requirement_level: recommended
YAML
reject() {
    reason=$1
    shift
    if mixed_import "$@" >"$tmp/unsafe" 2>"$tmp/error"; then
        printf 'Mixed base-signal import unexpectedly accepted: %s\n' "$reason" >&2
        exit 1
    fi
    test ! -s "$tmp/unsafe"
}
for kind in span event; do
    directory="$tmp/collision-$kind"
    run_package "$stock" "$directory-package" -r "$directory"
    "$cue" export "$directory-package/resolved.yaml" >"$tmp/collision-$kind.json"
    reject "$kind collision" "$directory/other.yaml" "$directory/modern.yaml"
    case "$kind" in
        span) grep -F '_spanTypes:' "$tmp/error" >/dev/null ;;
        event) grep -F '_eventNames:' "$tmp/error" >/dev/null ;;
    esac
done

python3 - "$tmp" <<'PY'
import json
from pathlib import Path
import sys

directory = Path(sys.argv[1])
def load(path):
    return json.loads((directory / path).read_text())

canonical = load("canonical.json")
assert set(canonical["metrics"]) == {"lab.legacy", "lab.modern"}
assert set(canonical["spans"]) == {"lab.legacy", "lab.modern"}
assert set(canonical["events"]) == {"lab.finished", "lab.modern"}
legacy_span = canonical["spans"]["lab.legacy"]
assert legacy_span["name"] == {"note": "Legacy {lab.new}"}
assert legacy_span["kind"] == "client"
assert legacy_span["attributes"]["lab.new"]["sampling_relevant"] is True
assert canonical["spans"]["lab.modern"]["attributes"]["lab.old"]["sampling_relevant"] is False
assert canonical["events"]["lab.modern"]["attributes"]["lab.old"]["examples"] == ["two", "one"]
assert canonical["explicit_requirements"]["spans"] == {"lab.legacy": {}, "lab.modern": {"requirement_level": "opt_in"}}
assert canonical["explicit_requirements"]["events"] == {"lab.finished": {"requirement_level": "opt_in"}, "lab.modern": {}}
assert {group["id"] for group in load("source.json")[0]["definition"]["groups"]} >= {"span.lab.legacy", "event.alias_source"}

downstream = load("downstream.json")
(span,) = downstream["refinements"]["spans"]
(event,) = downstream["refinements"]["events"]
assert span["type"] == "lab.legacy" and span["id"] == "lab.span.child"
assert span["name"] == {"note": "Legacy {lab.new}"}
assert "requirement_level" not in span and span["attributes"][0]["sampling_relevant"] is True
assert event["name"] == "lab.finished" and event["id"] == "lab.event.child"
assert event["requirement_level"] == "opt_in"
for signal in (span, event):
    (binding,) = signal["attributes"]
    attribute = downstream["attribute_catalog"][binding["base"]]
    assert downstream["dependencies"][attribute["provenance"]["source"]] == "https://mixed.example/schemas/1.0.0"

for kind, field, identity in (("span", "type", "lab.dupe"), ("event", "name", "lab.finished")):
    collision = load(f"collision-{kind}.json")
    assert sum(signal[field] == identity for signal in collision["registry"][kind + "s"]) == 2
    diagnostics = load(f"collision-{kind}-package.diag")
    assert any(
        d["diagnostic"]["severity"] == "Warning"
        and d["error"].get("CollidingV2SignalId", {}).get("signal_id") == identity for d in diagnostics
    )
PY

sed '/name: lab.finished/d' "$tmp/mixed/other.yaml" >"$tmp/unnamed-event.yaml"
sed '/type: event/a\    body: ignored-by-scoped-schema' "$tmp/mixed/other.yaml" >"$tmp/body-event.yaml"
sed '/span_kind: client/d' "$tmp/mixed/other.yaml" >"$tmp/unspecified-kind.yaml"
sed '/type: span/a\    extends: span.lab.base' "$tmp/mixed/other.yaml" >"$tmp/extended-span.yaml"
sed 's/^    name: {note:.*}$/    name: {templates: ["{lab.old}"]}/' "$tmp/mixed/modern.yaml" >"$tmp/span-template.yaml"
for unsupported in unnamed-event body-event unspecified-kind extended-span; do
    reject "$unsupported" "$tmp/$unsupported.yaml" "$tmp/mixed/modern.yaml"
done
reject span-template "$tmp/mixed/other.yaml" "$tmp/span-template.yaml"
# Legacy allows an absent naming note, unlike scoped modern span input.
mkdir "$tmp/legacy-no-span-name"
cp "$tmp/mixed/manifest.yaml" "$tmp/mixed/modern.yaml" "$tmp/legacy-no-span-name/"
sed '/name: "Legacy {lab.new}"/d' "$tmp/mixed/other.yaml" >"$tmp/legacy-no-span-name/other.yaml"
mixed_import "$tmp/legacy-no-span-name/other.yaml" "$tmp/legacy-no-span-name/modern.yaml" >"$tmp/unnamed-span.cue"
run_package "$stock" "$tmp/unnamed-span-stock" -r "$tmp/legacy-no-span-name"
run_package "$native" "$tmp/unnamed-span-native" --cue-file "$tmp/unnamed-span.cue" --cue-file "$tmp/publication.cue"
parity "$tmp/unnamed-span-native" "$tmp/unnamed-span-stock"
test "$("$cue" export "$tmp/unnamed-span-native/resolved.yaml" -e 'len(registry.spans[0].name)')" = 0
printf '%s\n' 'CUE mixed spans/events: stock package and downstream parity, exact names and presence, normalized collisions refused.'
