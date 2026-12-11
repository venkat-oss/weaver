#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
cue=${CUE:-cue}
case "$native" in
    /*) ;;
    */*) native=$PWD/$native ;;
esac
fixture=$PWD/cue-native/testdata/live-check-oracle
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"$stock" --version | grep -Fx 'weaver 0.29.0' >/dev/null
"$cue" export cue-native/registry.cue cue-native/import-v2.cue \
    "$fixture/registry/model.yaml" -l source: -e registry >"$tmp/model.json"
"$cue" import -p registry -l registry: "$tmp/model.json" -o "$tmp/model.cue"
cat >"$tmp/publication.cue" <<'CUE'
package registry
publication: schema_url: "https://test.example/live-check/1.0.0"
CUE
cat >"$tmp/unsupported.cue" <<'CUE'
package registry
registry: attributes: "demo.unsupported.array": {
    type: "int[]"
    brief: "Unsupported array in local scalar replay scope."
    stability: "stable"
}
CUE
cat >"$tmp/noop.rego" <<'REGO'
package live_check_advice
import rego.v1
deny contains {} if false
REGO
# Let the matcher supply the signal identity. Stock 0.29.0 and the
# source-built serializer differ on preserving an explicit input span type.
sed 's/,"type":"demo.checkout"//g' "$fixture/samples.json" >"$tmp/samples.json"
printf '%s\n' '[{"span":{"name":"checkout-good","kind":"internal"}},{"resource":{"attributes":[]}}]' >"$tmp/non-span.json"
cp "$fixture/matcher.toml" "$tmp/raw.toml"
cat "$fixture/matcher.toml" "$fixture/scoped.toml" >"$tmp/scoped.toml"
cp "$tmp/scoped.toml" "$tmp/waived.toml"
cat >>"$tmp/waived.toml" <<'TOML'

[[live-check.finding_filters]]
signal_type = "span"
sample_names = ["checkout-miss*"]
exclude = ["required_attribute_not_present"]
TOML
printf '[live-check]\nadvice_data = "%s"\n' "$tmp/no-advice-data" >"$tmp/legacy-advice.toml"

expect() {
    label=$1
    want=$2
    shift 2
    rc=0
    "$@" >"$tmp/$label.json" 2>"$tmp/$label.stderr" || rc=$?
    if [ "$rc" -ne "$want" ]; then
        printf '%s: expected exit %s, got %s\n' "$label" "$want" "$rc" >&2
        cat "$tmp/$label.stderr" >&2
        exit 1
    fi
}
native() {
    cfg=$1
    shift
    "$native" --quiet --config "$tmp/$cfg.toml" registry live-check --v2 \
        --diagnostic-format json --cue-file "$tmp/model.cue" --cue-file "$tmp/publication.cue" "$@"
}
for cfg in raw scoped waived; do
    want=1
    if [ "$cfg" = waived ]; then want=0; fi
    expect "stock-$cfg" "$want" "$stock" --quiet --config "$tmp/$cfg.toml" registry live-check \
        --v2 --skip-policies -r "$fixture/registry" --input-source "$tmp/samples.json" \
        --input-format json --format json --advice-policies "$tmp/noop.rego"
    expect "native-$cfg" "$want" native "$cfg" --skip-policies --cue-skip-live-advice \
        --input-source "$tmp/samples.json" --input-format json --format json
done
local_native() {
    "$native" --quiet --config "$tmp/raw.toml" registry live-check --v2 \
        --diagnostic-format json --cue-local-directory --skip-policies --cue-skip-live-advice \
        --input-source "$tmp/samples.json" --input-format json --format json "$@"
}
expect native-directory 1 local_native -r "$fixture/registry"
# A conventional local template named json must not replace built-in output.
mkdir -p "$tmp/decoy/live_check_templates/json"
printf 'invalid: [\n' >"$tmp/decoy/live_check_templates/json/weaver.yaml"
decoy() (
    cd "$tmp/decoy"
    native raw --skip-policies --cue-skip-live-advice --input-source "$tmp/samples.json" \
        --input-format json --format json
)
expect native-decoy 1 decoy
bad() {
    label=$1
    message=$2
    shift 2
    expect "$label" 1 "$@"
    test ! -s "$tmp/$label.json"
    grep -F "$message" "$tmp/$label.stderr" >/dev/null
}
mkdir "$tmp/invalid-registry"
cp "$fixture/registry/manifest.yaml" "$tmp/invalid-registry"
sed 's/ref: demo.checkout.id/ref: demo.absent/' "$fixture/registry/model.yaml" \
    >"$tmp/invalid-registry/model.yaml"
grep -F 'demo.absent' "$tmp/invalid-registry/model.yaml" >/dev/null
bad directory-reference demo.absent local_native -r "$tmp/invalid-registry"
bad advice-ack 'requires --cue-skip-live-advice' native raw --skip-policies --input-source "$tmp/missing"
bad registry-policy 'cannot enforce Weaver policies' native raw --cue-skip-live-advice --input-source "$tmp/missing"
bad legacy-rego 'legacy registry policies' native raw --skip-policies --cue-skip-live-advice \
    --policy "$tmp/missing" --input-source "$tmp/missing"
bad legacy-advice 'legacy live advice options' native legacy-advice --skip-policies --cue-skip-live-advice \
    --input-source "$tmp/missing"
bad otlp-input 'local JSON sample file' native raw --skip-policies --cue-skip-live-advice \
    --input-source otlp --format json
bad otlp-port 'does not accept OTLP listener options' native raw --skip-policies --cue-skip-live-advice \
    --otlp-grpc-port 0 --input-source "$tmp/missing"
bad otlp-emit 'does not emit OTLP logs' native raw --skip-policies --cue-skip-live-advice \
    --emit-otlp-logs --input-source "$tmp/missing"
bad template 'without templates' native raw --skip-policies --cue-skip-live-advice --format ansi \
    --input-source "$tmp/missing"
bad sample-kind 'only spans without events or links' native raw --skip-policies --cue-skip-live-advice \
    --input-source "$tmp/non-span.json" --input-format json --format json
bad registry-shape '_liveCheckLocalScalarSpansOnly' native raw --skip-policies --cue-skip-live-advice \
    --input-source "$tmp/samples.json" --input-format json --format json --cue-file "$tmp/unsupported.cue"

python3 - "$tmp" <<'PY'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
decoder = json.JSONDecoder()

def docs(name):
    data = (root / f"{name}.json").read_text().lstrip()
    result = []
    while data:
        item, end = decoder.raw_decode(data)
        result.append(item)
        data = data[end:].lstrip()
    return result

for case in ("raw", "scoped", "waived"):
    actual = docs(f"native-{case}")
    expected = docs(f"stock-{case}")
    assert len(actual) == 4 and actual == expected, (case, actual, expected)
    assert actual[-1]["total_advisories"] == {"raw": 2, "scoped": 1, "waived": 0}[case]
assert docs("native-decoy") == docs("native-raw")
assert docs("native-directory") == docs("stock-raw")
PY
printf '%s\n' 'CUE live-check replay: verified stock span findings, filtering, statistics, and fail-closed input/options.'
