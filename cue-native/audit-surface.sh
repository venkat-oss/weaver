#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
LC_ALL=C
export LC_ALL
sed -n 's/^## `\(weaver[^\`]*\)`$/\1/p' docs/usage.md | sort >"$tmp/documented"
sed -n 's/^| `\(weaver[^\`]*\)` |.*$/\1/p' cue-native/MIGRATION.md | sort >"$tmp/inventory"
test -s "$tmp/documented"
diff -u "$tmp/documented" "$tmp/inventory"
cargo tree --locked --offline -p weaver -e normal,build --prefix none --format '{p}' >"$tmp/tree"
printf '%s\n' 'Legacy engines reachable in the default CLI dependency graph:'
grep -E '^(minijinja[^ ]* |jaq-[^ ]+ |regorus )' "$tmp/tree" | sort -u || :
