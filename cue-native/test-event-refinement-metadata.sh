#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
ref=${WEAVER:-weaver}
fork=${WEAVER_CLI:-target/debug/weaver}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/registry"
printf '# No overrides.\n' >"$tmp/config.toml"
cat >"$tmp/registry/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://test.example/schemas/1.0.0
stability: stable
description: HTTP histogram registry for the CUE package test.
YAML
cat >"$tmp/registry/model.yaml" <<'YAML'
file_format: definition/2
events:
  - name: lab.event
    brief: Base event.
    note: Base note.
    stability: stable
    requirement_level: opt_in
  - name: lab.retired
    brief: Deprecated base event.
    stability: development
    deprecated:
      reason: renamed
      renamed_to: lab.event
event_refinements:
  - id: lab.event.new
    ref: lab.event
  - id: lab.event.old
    ref: lab.event
    note: Refined note.
    stability: development
    deprecated:
      reason: renamed
      renamed_to: lab.event.new
  - id: lab.retired.inherit
    ref: lab.retired
YAML
stock() { "$ref" --quiet --config "$tmp/config.toml" registry "$@"; }
native() { "$fork" --quiet --config "$tmp/config.toml" registry "$@"; }
stock package --v2 --skip-policies -r "$tmp/registry" --resolved-registry-uri resolved.yaml -o "$tmp/stock"
# Stock and CUE consume the identical source; direct canonical readback
# also checks that an inherited rename is not marked as newly authored.
cue-native/import-v2.sh --signals "$tmp/registry/model.yaml" >"$tmp/import.json"
cue export cue-native/registry.cue cue-native/import-v2.cue "$tmp/registry/model.yaml" -l source: -e resolvedRegistry >"$tmp/model.json"
# Build the native authoring input from the validated adapter's registry,
# not from the already materialized output or the stock package.
cue export cue-native/registry.cue cue-native/import-v2.cue "$tmp/registry/model.yaml" -l source: -e registry >"$tmp/native.json"
cue import -p registry -l registry: "$tmp/native.json" -o "$tmp/native.cue"
native check --v2 --skip-policies --cue-file "$tmp/native.cue"
native package --v2 --skip-policies --cue-file "$tmp/native.cue" --cue-file cue-native/testdata/package/publication.cue \
    --resolved-registry-uri resolved.yaml -o "$tmp/native-pkg"
cue import -f -p registry -l actual: "$tmp/native-pkg/resolved.yaml" -o "$tmp/actual.cue"
cue import -f -p registry -l expected: "$tmp/stock/resolved.yaml" -o "$tmp/expected.cue"
cue export cue-native/testdata/scalars/package-oracle.cue "$tmp/actual.cue" "$tmp/expected.cue" -e parity >/dev/null
python3 - "$tmp/model.json" <<'PY'
import json
import sys

m = json.load(open(sys.argv[1]))
base = m["events"]["lab.event"]
refined = m["refinements"]["events"]
old, new, inherited = [refined[n] for n in ("lab.event.old", "lab.event.new", "lab.retired.inherit")]
assert old["parent"] == old["resolved"]["name"] == "lab.event"
assert old["resolved"]["note"] == "Refined note." and old["resolved"]["stability"] == "development"
assert old["resolved"]["deprecated"]["renamed_to"] == "lab.event.new"
assert old["resolved"]["deprecated"]["note"] == "Replaced by `lab.event.new`."
assert old["resolved"]["requirement_level"] == "opt_in"
assert new["resolved"] == base and "deprecated" not in base
assert inherited["resolved"] == m["events"]["lab.retired"]
assert "deprecated" not in inherited["declaration"] and "deprecated" not in inherited["overrides"]
PY

cp "$tmp/registry/model.yaml" "$tmp/valid.yaml"
python3 - "$tmp" <<'PY'
from pathlib import Path
import sys

p = Path(sys.argv[1])
valid = (p / "valid.yaml").read_text()
dep = "    deprecated:\n      reason: renamed\n      renamed_to: lab.event.new\n"
(p / "base-target.yaml").write_text(valid.replace(dep, "").replace("    requirement_level: opt_in\n",
                                                                 "    requirement_level: opt_in\n" + dep))
for name, target in [("missing-target", "lab.missing"), ("self-target", "lab.event.old")]:
    (p / (name + ".yaml")).write_text(valid.replace(dep, dep.replace("lab.event.new", target)))
PY
for invalid in base-target missing-target self-target; do
    cp "$tmp/$invalid.yaml" "$tmp/registry/model.yaml"
    if stock package --v2 --skip-policies -r "$tmp/registry" --resolved-registry-uri resolved.yaml \
        -o "$tmp/stock-$invalid" >"$tmp/stock-out" 2>"$tmp/stock-err"; then
        echo "Stock accepted invalid event rename $invalid" >&2
        exit 1
    fi
    test ! -f "$tmp/stock-$invalid/resolved.yaml"
    case "$invalid" in
        self-target) grep -Ei 'rename.*itself' "$tmp/stock-err" >/dev/null || { cat "$tmp/stock-err" >&2; exit 1; } ;;
        *) grep -Ei 'not found|non-existent|does not exist|is renamed to.*but no event' "$tmp/stock-err" >/dev/null || { cat "$tmp/stock-err" >&2; exit 1; } ;;
    esac
    if cue-native/import-v2.sh --signals "$tmp/$invalid.yaml" >"$tmp/cue-out" 2>"$tmp/cue-err"; then
        echo "CUE accepted invalid event rename $invalid" >&2
        exit 1
    fi
    test ! -s "$tmp/cue-out"
    grep 'renamed_to' "$tmp/cue-err" >/dev/null
done
printf '%s\n' 'CUE event refinement metadata: stock package parity, stable parent name, and typed rename refusals.'
