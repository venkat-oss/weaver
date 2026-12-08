#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
cd "$(dirname "$0")/.."
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
cue=${CUE:-cue}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
leaf=https://provider.example/schemas/1.0.0
left=https://left.example/schemas/1.0.0
right=https://right.example/schemas/1.0.0
top=https://top.example/schemas/1.0.0
mkdir "$tmp/leaf" "$tmp/left" "$tmp/right" "$tmp/top"
manifest() {
    printf 'file_format: definition_manifest/2.0\nschema_url: %s\nstability: stable\n' "$2" >"$tmp/$1/manifest.yaml"
}
cat >"$tmp/config.toml" <<TOML
[resolve.schema_url_overrides]
"$leaf" = "$tmp/leaf-package"
TOML
stock_package() {
    "$stock" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies -r "$tmp/$1" \
        --resolved-registry-uri resolved.yaml -o "$tmp/$2"
}
native_package() {
    output=$1
    shift
    "$native" --quiet registry package --v2 --skip-policies \
        --resolved-registry-uri resolved.yaml -o "$tmp/$output" "$@"
}
manifest leaf "$leaf"
printf 'file_format: definition/2\nmetrics:\n' >"$tmp/leaf/metrics.yaml"
for name in demo.frontend.count demo.backend.count demo.worker.count demoXbackend.count; do
    cat >>"$tmp/leaf/metrics.yaml" <<YAML
  - name: $name
    instrument: counter
    unit: "{request}"
    brief: Requests.
    stability: stable
YAML
done
stock_package leaf leaf-package
manifest left "$left"
manifest right "$right"
for branch in left right; do
    cat >>"$tmp/$branch/manifest.yaml" <<YAML
dependencies:
  - schema_url: $leaf
    registry_path: '$tmp/leaf-package'
YAML
    cat >"$tmp/$branch/metrics.yaml" <<'YAML'
file_format: definition/2
imports:
  metrics: ['*']
YAML
    stock_package "$branch" "$branch-package"
    cue-native/read-metric-provider.sh --catalog "$tmp/$branch-package" "$tmp/leaf-package" >"$tmp/$branch.cue"
done
manifest top "$top"
cat >>"$tmp/top/manifest.yaml" <<YAML
dependencies:
  - schema_url: $left
    registry_path: '$tmp/left-package'
  - schema_url: $right
    registry_path: '$tmp/right-package'
YAML
cat >"$tmp/top/metrics.yaml" <<'YAML'
file_format: definition/2
imports:
  metrics:
    - demo.{frontend,backend}.count
    - demo.backend.count
    - demo.missing.*
YAML
stock_package top stock >"$tmp/stock-log" 2>&1
cat >"$tmp/root.cue" <<CUE
package registry
publication: {schema_url: "$top", stability: "stable"}
registry: metric_selectors: {
    providers: ["$left", "$right"]
    patterns: ["demo.{frontend,backend}.count", "demo.backend.count", "demo.missing.*"]
}
CUE
native_package native --cue-file "$tmp/root.cue" --cue-file "$tmp/left.cue" --cue-file "$tmp/right.cue" >"$tmp/native-log" 2>&1
native_package reversed --cue-file "$tmp/root.cue" --cue-file "$tmp/right.cue" --cue-file "$tmp/left.cue" >"$tmp/reversed-log" 2>&1
for log in stock native reversed; do
    grep -F 'demo.missing.*' "$tmp/$log-log" >/dev/null
    if grep -F 'demo.backend.count` under' "$tmp/$log-log" >/dev/null; then
        echo "Overlapping exact selector was incorrectly reported unmatched ($log)" >&2; exit 1
    fi
done
for artifact in manifest resolved; do
    cmp "$tmp/native/$artifact.yaml" "$tmp/reversed/$artifact.yaml"
    "$cue" import -f -p registry -l actual: "$tmp/native/$artifact.yaml" -o "$tmp/actual.cue"
    "$cue" import -f -p registry -l expected: "$tmp/stock/$artifact.yaml" -o "$tmp/expected.cue"
    "$cue" export cue-native/testdata/package/cli-parity.cue "$tmp/actual.cue" "$tmp/expected.cue" -e parity >/dev/null
done
cat >"$tmp/assert.cue" <<CUE
package registry
parity: true &
    ([for m in actual.registry.metrics {m.name}] == ["demo.backend.count", "demo.frontend.count"]) &
    ([for m in actual.registry.metrics {actual.dependencies[m.provenance.source]}] == ["$leaf", "$leaf"])
actual: _
CUE
"$cue" export "$tmp/actual.cue" "$tmp/assert.cue" -e parity >/dev/null
for cmd in check stats; do
    case "$cmd" in check) set -- --skip-policies ;; stats) set -- --format json ;; esac
    "$native" --quiet registry "$cmd" --v2 "$@" --cue-file "$tmp/root.cue" --cue-file "$tmp/left.cue" --cue-file "$tmp/right.cue" >"$tmp/$cmd.out" 2>"$tmp/$cmd.err"
    grep -F 'demo.missing.*' "$tmp/$cmd.err" >/dev/null
done

# An all-unmatched set still publishes an empty metric registry and keeps
# both dependency edges.
cp "$tmp/top/metrics.yaml" "$tmp/top/original"
sed '/    - demo\./d' "$tmp/top/original" >"$tmp/top/metrics.yaml"
printf '    - demo.missing.*\n' >>"$tmp/top/metrics.yaml"
sed 's/"demo.{frontend,backend}.count", "demo.backend.count", //' "$tmp/root.cue" >"$tmp/empty.cue"
stock_package top stock-empty >"$tmp/stock-empty.log" 2>&1
native_package native-empty --cue-file "$tmp/empty.cue" --cue-file "$tmp/left.cue" --cue-file "$tmp/right.cue" >"$tmp/native-empty.log" 2>&1
for artifact in manifest resolved; do
    "$cue" import -f -p registry -l actual: "$tmp/native-empty/$artifact.yaml" -o "$tmp/actual.cue"
    "$cue" import -f -p registry -l expected: "$tmp/stock-empty/$artifact.yaml" -o "$tmp/expected.cue"
    "$cue" export cue-native/testdata/package/cli-parity.cue "$tmp/actual.cue" "$tmp/expected.cue" -e parity >/dev/null
done
mv "$tmp/top/original" "$tmp/top/metrics.yaml"

# A malformed glob is fatal even when another selector would match.
printf '    - "demo.["\n' >>"$tmp/top/metrics.yaml"
if stock_package top bad-stock >"$tmp/bad-stock.log" 2>&1; then
    echo 'Stock accepted an invalid glob' >&2; exit 1
fi
sed 's/"demo.missing.\*"/"demo.["/' "$tmp/root.cue" >"$tmp/bad.cue"
if native_package bad-native --cue-file "$tmp/bad.cue" --cue-file "$tmp/left.cue" --cue-file "$tmp/right.cue" >"$tmp/bad-native.log" 2>&1; then
    echo 'CUE accepted an invalid glob' >&2; exit 1
fi
for kind in stock native; do
    grep -F 'demo.[' "$tmp/bad-$kind.log" >/dev/null
    test ! -e "$tmp/bad-$kind/resolved.yaml"
done
if native_package missing-branch --cue-file "$tmp/root.cue" --cue-file "$tmp/left.cue" >"$tmp/missing.log" 2>&1; then
    echo 'CUE accepted a missing catalog' >&2; exit 1
fi
grep -F _catalogPinsMatch "$tmp/missing.log" >/dev/null
test ! -e "$tmp/missing-branch"
# A selected name independently owned by the other branch is not a duplicate
# delivery. Use a separately packaged rival to prove the conflict is fatal.
head -n 2 "$tmp/leaf/metrics.yaml" >"$tmp/right/metrics.yaml"
sed -n '/  - name: demo.backend.count/,/    stability: stable/p' "$tmp/leaf/metrics.yaml" >>"$tmp/right/metrics.yaml"
stock_package right rival-package
sed -i '$d' "$tmp/top/metrics.yaml"
sed -i "s|$tmp/right-package|$tmp/rival-package|" "$tmp/top/manifest.yaml"
cue-native/read-metric-provider.sh --catalog "$tmp/rival-package" "$tmp/leaf-package" >"$tmp/rival.cue"
if stock_package top rival-stock >"$tmp/rival-stock.log" 2>&1; then
    echo 'Stock accepted rival metric owners' >&2; exit 1
fi
if native_package rival-native --cue-file "$tmp/root.cue" --cue-file "$tmp/left.cue" --cue-file "$tmp/rival.cue" >"$tmp/rival-native.log" 2>&1; then
    echo 'CUE accepted rival metric owners' >&2; exit 1
fi
grep -F demo.backend.count "$tmp/rival-stock.log" >/dev/null
grep -F _metricOwnersAgree "$tmp/rival-native.log" >/dev/null
test ! -e "$tmp/rival-native"
printf '%s\n' 'CUE metric globs: stock artifact parity, overlapping selector accounting, unmatched warning, malformed glob refusal, and original-owner deduplication.'
