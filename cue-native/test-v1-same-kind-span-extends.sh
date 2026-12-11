#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."

cue=${CUE:-cue}
stock=${WEAVER:-weaver}
test "$("$stock" --version)" = 'weaver 0.29.0'
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/source"
cat >"$tmp/source/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://lab.example/genai/1.0.0
stability: development
YAML
printf 'package registry\npublication: {schema_url: "https://lab.example/genai/1.0.0", stability: "development"}\n' >"$tmp/publication.cue"
printf '# Intentionally empty.\n' >"$tmp/config.toml"

package_pair() {
    case_dir=$1
    "$stock" --quiet --config "$tmp/config.toml" registry package -r "$case_dir/source" --v2 \
        --skip-policies --resolved-registry-uri resolved.yaml -o "$case_dir/stock"
    CUE="$cue" cue-native/import-mixed.sh --with-sources "$case_dir/source/model.yaml" >"$case_dir/native.cue"
    if [ -n "${WEAVER_CLI:-}" ]; then
        "$WEAVER_CLI" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies \
            --diagnostic-format json --cue-file "$case_dir/native.cue" --cue-file "$tmp/publication.cue" \
            --resolved-registry-uri resolved.yaml -o "$case_dir/native"
    else
        CUE="$cue" cue-native/package.sh "$case_dir/native" "$case_dir/native.cue" "$tmp/publication.cue"
    fi
}
# Verify the child is a refinement, with inherited use-site fields and
# child metadata that does not leak back onto the parent.
cat >"$tmp/source/model.yaml" <<'YAML'
groups:
  - id: registry.lab
    type: attribute_group
    brief: Canonical attribute.
    attributes:
      - id: lab.alpha
        type: int
        stability: development
        brief: Canonical definition.
  - id: span.lab.base
    type: span
    stability: development
    span_kind: client
    brief: Parent.
    note: Parent-only note.
    name: Parent-only naming note.
    attributes:
      - ref: lab.alpha
        requirement_level: required
        sampling_relevant: true
  - id: span.lab.child
    type: span
    extends: span.lab.base
    stability: stable
    span_kind: client
    brief: Child.
    attributes:
      - ref: lab.alpha
        brief: Child use-site brief.
YAML
package_pair "$tmp"
"$cue" export "$tmp/stock/resolved.yaml" >"$tmp/control-stock.json"
"$cue" export "$tmp/native/resolved.yaml" >"$tmp/control-native.json"
python3 - "$tmp" <<'PYCONTROL'
import json
from pathlib import Path
import sys
root = Path(sys.argv[1])
stock, native = (json.loads((root / f"control-{impl}.json").read_text()) for impl in ("stock", "native"))
assert stock == native
parent, child = native["refinements"]["spans"]
parent_base, = native["registry"]["spans"]
assert parent["id"] == parent["type"] == parent_base["type"] == "lab.base"
assert child["id"] == "lab.child" and child["type"] == "lab.base"
assert "note" in parent and "note" not in child
assert "note" in parent["name"] and child["name"] == {}
use, = child["attributes"]
assert use["requirement_level"] == "required" and use["sampling_relevant"] is True
assert native["attribute_catalog"][use["base"]]["brief"] == "Child use-site brief."
PYCONTROL

reject() {
    diagnostic=$1
    if CUE="$cue" cue-native/import-mixed.sh --with-sources "$tmp/bad.yaml" >"$tmp/refused.cue" 2>"$tmp/refused.err"; then
        echo "unexpected successful import (expected: $diagnostic)" >&2
        exit 1
    fi
    test ! -s "$tmp/refused.cue"
    grep -F "$diagnostic" "$tmp/refused.err" >/dev/null || { cat "$tmp/refused.err" >&2; return 1; }
}
control="$tmp/source/model.yaml"
sed 's/extends: span.lab.base/extends: lab.base/' "$control" >"$tmp/bad.yaml"
reject 'unresolved V1 private attribute helper lab.base'
sed '/id: span.lab.base/a\    extends: span.lab.child' "$control" >"$tmp/bad.yaml"
reject 'nested or cyclic V1 same-kind span extension'
sed '/id: span.lab.child/,$s/span_kind: client/span_kind: server/' "$control" >"$tmp/bad.yaml"
reject 'V1 span refinement changes the parent kind'
sed '/id: span.lab.child/a\    requirement_level: opt_in' "$control" >"$tmp/bad.yaml"
reject 'explicit V1 same-kind span signal requirement'
sed '/brief: Child use-site brief\./a\      - ref: lab.alpha' "$control" >"$tmp/bad.yaml"
reject 'duplicate V1 span refinement attribute reference'

# The internal omission marker cannot be supplied by a V2 YAML author.
printf 'file_format: definition/2\nspan_refinements:\n  - {id: child, ref: base, legacy_omit_parent_note: true}\n' >"$tmp/v2.yaml"
if "$cue" export cue-native/registry.cue cue-native/import-v2.cue "$tmp/v2.yaml" -l source: -e registry >"$tmp/v2.json" 2>"$tmp/v2.err"; then
    echo 'V2 source admitted the internal V1 projection marker' >&2
    exit 1
fi
test ! -s "$tmp/v2.json"
grep -F 'legacy_omit_parent_note: field not allowed' "$tmp/v2.err" >/dev/null

printf '%s\n' 'Same-kind V1 span projection and scoped refusal cases match pinned expectations.'
