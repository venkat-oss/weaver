#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
stock=${WEAVER:-weaver}
weaver=${WEAVER_CLI:-target/debug/weaver}
cue=${CUE:-cue}
test "$("$stock" --version)" = 'weaver 0.29.0'
export CUE_REGISTRY=none NO_COLOR=1
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/src"
: >"$tmp/empty.toml"
cp cue-native/testdata/instruments/model.yaml "$tmp/src/model.yaml"
cat >"$tmp/src/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://example.test/ab/1.0.0
stability: stable
description: A/B metric registry.
YAML
cat >"$tmp/publication.cue" <<'CUE'
package registry
publication: {
    schema_url: "https://example.test/ab/1.0.0"
    stability: "stable"
    description: "A/B metric registry."
}
CUE
"$cue" export cue-native/registry.cue cue-native/import-v2.cue "$tmp/src/model.yaml" \
    -l source: -e registry >"$tmp/registry.json"
"$cue" import -p registry -l registry: "$tmp/registry.json" -o "$tmp/registry.cue"
run() {
    bin=$1; verb=$2; shift 2
    "$bin" --quiet --config "$tmp/empty.toml" registry "$verb" --v2 \
        --skip-policies=true --diagnostic-format json "$@"
}
run "$stock" check -r "$tmp/src" >"$tmp/check-stock.log" 2>&1
run "$weaver" check -r "$tmp/src" >"$tmp/check-legacy.log" 2>&1
cmp "$tmp/check-stock.log" "$tmp/check-legacy.log"
run "$weaver" check --cue-file "$tmp/registry.cue" >"$tmp/check-native.log" 2>&1
test ! -s "$tmp/check-native.log"
package() {
    bin=$1; dest=$2; shift 2
    run "$bin" package --resolved-registry-uri resolved.yaml -o "$dest" "$@"
}
package "$stock" "$tmp/stock" -r "$tmp/src" >"$tmp/package-stock.log" 2>&1
package "$weaver" "$tmp/legacy" -r "$tmp/src" >"$tmp/package-legacy.log" 2>&1
cmp "$tmp/package-stock.log" "$tmp/package-legacy.log"
package "$weaver" "$tmp/native" --cue-file "$tmp/registry.cue" --cue-file "$tmp/publication.cue"
for file in manifest resolved; do
    cmp "$tmp/stock/$file.yaml" "$tmp/legacy/$file.yaml"
    "$cue" export "$tmp/stock/$file.yaml" >"$tmp/stock.json"
    "$cue" export "$tmp/native/$file.yaml" >"$tmp/native.json"
    python3 - "$tmp/stock.json" "$tmp/native.json" <<'PY'
import json
from pathlib import Path
import sys

a, b = (json.loads(Path(p).read_bytes()) for p in sys.argv[1:])
if a != b:
    raise SystemExit("Legacy and CUE package data differ")
PY
done
run "$weaver" generate markdown "$tmp/legacy-docs" -r "$tmp/src" \
    --templates tests/v2_forge/templates >"$tmp/docs-legacy.log" 2>&1
run "$weaver" generate cue-metric-markdown "$tmp/native-docs" --cue-file "$tmp/registry.cue"
diff -ru "$tmp/legacy-docs/metrics" "$tmp/native-docs/metrics"
printf 'package registry\nregistry: metrics: "app.duration": unit: "ms"\n' >"$tmp/conflict.cue"
if run "$weaver" check --cue-file "$tmp/registry.cue" --cue-file "$tmp/conflict.cue" \
    >"$tmp/conflict-check.log" 2>&1; then
    echo 'Check accepted a conflicting unit' >&2; exit 1
fi
if package "$weaver" "$tmp/rejected" --cue-file "$tmp/registry.cue" \
    --cue-file "$tmp/publication.cue" --cue-file "$tmp/conflict.cue" \
    >"$tmp/conflict-package.log" 2>&1; then
    echo 'Package accepted a conflicting unit' >&2; exit 1
fi
test ! -e "$tmp/rejected"
printf '%s\n' 'Same input: package data, Markdown bytes, and conflict refusal verified.'
