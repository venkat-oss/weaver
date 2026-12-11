#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# An explicit CUE schema freeze matches one exact stock after-resolution denial.
# This is a scoped migration example, not arbitrary Rego compatibility.
set -eu
cd "$(dirname "$0")/.."
cue=${CUE:-cue}
stock=${WEAVER:-weaver}
test "$("$stock" --version)" = 'weaver 0.29.0'
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

mkdir "$tmp/stock"
url=https://example.test/engine-disposition/1.0.0
alternate=https://example.test/engine-disposition/1.0.1
touch "$tmp/config.toml"
cat >"$tmp/stock/manifest.yaml" <<YAML
file_format: definition_manifest/2.0
schema_url: $url
stability: stable
YAML
cat >"$tmp/stock/definition.yaml" <<'YAML'
file_format: definition/2
metrics:
  - name: app.mode
    brief: Application mode.
    requirement_level: opt_in
    stability: stable
    instrument: gauge
    unit: "1"
YAML
cat >"$tmp/stock/custom.rego" <<'REGO'
package after_resolution
import rego.v1
deny contains {"id": "engine_disposition_custom_denial", "level": "violation", "message": "The explicitly authored policy denied this package."}
REGO
cat >"$tmp/registry.cue" <<CUE
package registry
registry: metrics: "app.mode": {
    brief: "Application mode."
    requirement_level: "opt_in"
    stability: "stable"
    instrument: "gauge"
    unit: "1"
}
publication: {
    schema_url: "$url"
    stability: "stable"
}
CUE
sed "s|$url|$alternate|" "$tmp/registry.cue" >"$tmp/alternate.cue"
cat >"$tmp/policy.cue" <<CUE
package registry
packagePolicy: rules: engine_disposition_custom_denial: {
    select: {kind: "schema_publication", schema_url: "$url"}
    diagnostic: {level: "violation", message: "The explicitly authored policy denied this package."}
}
CUE
cat >"$tmp/malformed.cue" <<CUE
package registry
packagePolicy: rules: "": {
    select: {kind: "schema_publication", schema_url: "$url"}
    diagnostic: {level: "violation", message: "Missing a meaningful finding ID."}
}
CUE

pinned_stock() {
    "$stock" --quiet --config "$tmp/config.toml" registry package --v2 -r "$tmp/stock" \
        --diagnostic-format json --resolved-registry-uri resolved.yaml -o "$1"
}
assert_denied() {
    log=$1
    shift
    status=0
    "$@" >"$log.stdout" 2>"$log.json" || status=$?
    test "$status" = 1
    test ! -s "$log.stdout"
}
sentinel() {
    mkdir "$1"
    printf 'do not replace resolved\n' >"$1/resolved.yaml"
    printf 'do not replace manifest\n' >"$1/manifest.yaml"
    stat -c '%i %y' "$1/"*.yaml >"$1.stat"
}
untouched() {
    test "$(cat "$1/resolved.yaml")" = 'do not replace resolved'
    test "$(cat "$1/manifest.yaml")" = 'do not replace manifest'
    stat -c '%i %y' "$1/"*.yaml >"$1.after"
    cmp "$1.stat" "$1.after"
}
sentinel "$tmp/stock-existing"
assert_denied "$tmp/stock-denial" pinned_stock "$tmp/stock-existing"
untouched "$tmp/stock-existing"

findings() {
    "$cue" export cue-native/registry.cue cue-native/materialized.cue cue-native/package-policy.cue \
        "$@" -e packageFindings
}
# Production calls vet -c on the whole snapshot, not just packageFindings.
"$cue" vet -c cue-native/registry.cue cue-native/materialized.cue cue-native/package-policy.cue     "$tmp/registry.cue" "$tmp/policy.cue"
"$cue" vet -c cue-native/registry.cue cue-native/materialized.cue cue-native/package-policy.cue     "$tmp/alternate.cue" "$tmp/policy.cue"
if "$cue" vet -c cue-native/registry.cue cue-native/materialized.cue cue-native/package-policy.cue     "$tmp/registry.cue" 2>"$tmp/empty-policy.err"; then
    echo 'Accepted empty explicit policy snapshot' >&2
    exit 1
fi
grep -q '_policy_has_enabled_rules' "$tmp/empty-policy.err"
findings "$tmp/registry.cue" "$tmp/policy.cue" >"$tmp/native.json"
findings "$tmp/alternate.cue" "$tmp/policy.cue" >"$tmp/alternate.json"
findings "$tmp/registry.cue" >"$tmp/unconfigured.json"
if findings "$tmp/registry.cue" "$tmp/malformed.cue" >"$tmp/bad.json" 2>"$tmp/bad.err"; then
    echo 'Accepted invalid typed publication denial' >&2
    exit 1
fi
test ! -s "$tmp/bad.json"

assert_same_finding() {
    python3 - "$tmp" "$@" <<'PY'
import json
from pathlib import Path
import sys
root = Path(sys.argv[1])
def read(name):
    return json.loads((root / (name + ".json")).read_text())
def denials(name):
    return [r["error"]["violation"] for r in read(name) if "violation" in r["error"]]
stock, = denials("stock-denial")
native, = read("native")
# Provenance paths differ; missing optional detail vs wire null is not a semantic finding difference.
def meaning(row):
    return {key: row.get(key) for key in ("id", "message", "level", "signal_type", "signal_name", "context")}
assert meaning(stock) == meaning(native)
assert read("alternate") == read("unconfigured") == []
for cli in sys.argv[2:]:
    candidate, = denials(cli)
    assert meaning(candidate) == meaning(stock)
PY
}
assert_same_finding

native_cli() {
    bin=$1
    dest=$2
    source=$3
    policy=$4
    "$bin" --quiet --config "$tmp/config.toml" registry package --v2 \
        --diagnostic-format json --resolved-registry-uri resolved.yaml -o "$dest" \
        --cue-file "$source" --cue-policy-file "$policy"
}
for profile in default engine-free; do
    case "$profile" in
        default) native=${WEAVER_CLI:-};;
        engine-free) native=${WEAVER_ENGINE_FREE:-};;
    esac
    [ -n "$native" ] || continue
    sentinel "$tmp/$profile-existing"
    assert_denied "$tmp/$profile-denial" native_cli "$native" "$tmp/$profile-existing" "$tmp/registry.cue" "$tmp/policy.cue"
    untouched "$tmp/$profile-existing"
    assert_same_finding "$profile-denial"
    assert_denied "$tmp/$profile-new" native_cli "$native" "$tmp/$profile-absent/path" "$tmp/registry.cue" "$tmp/policy.cue"
    test ! -e "$tmp/$profile-absent"
    assert_same_finding "$profile-new"
    assert_denied "$tmp/$profile-bad" native_cli "$native" "$tmp/$profile-malformed" "$tmp/registry.cue" "$tmp/malformed.cue"
    test ! -e "$tmp/$profile-malformed"
    native_cli "$native" "$tmp/$profile-allowed" "$tmp/alternate.cue" "$tmp/policy.cue"
    test -f "$tmp/$profile-allowed/manifest.yaml"
    test -f "$tmp/$profile-allowed/resolved.yaml"
done
