#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
cd "$(dirname "$0")/.."
ref=${WEAVER:-weaver}
fork=${WEAVER_CLI:-target/debug/weaver}
cue=${CUE:-cue}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
old=https://example.com/c/1.1.0
new=https://example.com/c/1.2.0
branch=https://example.com/a/0.1.0
root=https://example.com/root/0.1.0
mkdir "$tmp/old" "$tmp/new" "$tmp/branch" "$tmp/root"
manifest() {
    printf 'file_format: definition_manifest/2.0\nschema_url: %s\nstability: stable\n' "$2" >"$tmp/$1/manifest.yaml"
}
stock() {
    "$ref" --quiet --config "$tmp/config.toml" registry "$@"
}
package_stock() {
    stock package --v2 --skip-policies -r "$tmp/$1" --resolved-registry-uri resolved.yaml -o "$tmp/$2"
}
native() {
    "$fork" --quiet registry "$@" --v2 --cue-file "$tmp/root.cue" --cue-file "$tmp/branch.cue"
}
package_native() {
    output=$1
    shift
    native package --skip-policies --resolved-registry-uri resolved.yaml -o "$tmp/$output" "$@"
}
cat >"$tmp/config.toml" <<TOML
[resolve.schema_url_overrides]
"$old" = "$tmp/old-package"
"$new" = "$tmp/new-package"
"$branch" = "$tmp/branch"
TOML
manifest old "$old"
manifest new "$new"
cat >"$tmp/old/model.yaml" <<'YAML'
file_format: definition/2
attributes:
  - key: c.attr
    type: string
    stability: development
    brief: Original brief.
    note: Original note.
    examples: old
YAML
sed 's/Original/Newer/g; s/development/stable/; s/examples: old/examples: new/' "$tmp/old/model.yaml" >"$tmp/new/model.yaml"
package_stock old old-package
package_stock new new-package
manifest branch "$branch"
cat >>"$tmp/branch/manifest.yaml" <<YAML
dependencies:
  - schema_url: $old
    registry_path: '$tmp/old-package'
YAML
cat >"$tmp/branch/model.yaml" <<'YAML'
file_format: definition/2
metrics:
YAML
for type in inherit override repeat; do
    cat >>"$tmp/branch/model.yaml" <<YAML
  - name: a.$type
    instrument: counter
    unit: "{item}"
    brief: A counter.
    stability: stable
    requirement_level: recommended
    attributes:
      - ref: c.attr
        requirement_level: required
YAML
    case $type in
        override) printf '        brief: Consumer brief.\n' >>"$tmp/branch/model.yaml" ;;
        repeat) printf '        brief: Original brief.\n' >>"$tmp/branch/model.yaml" ;;
    esac
done
package_stock branch branch-package
manifest root "$root"
cat >>"$tmp/root/manifest.yaml" <<YAML
dependencies:
  - schema_url: $branch
    registry_path: '$tmp/branch'
  - schema_url: $new
    registry_path: '$tmp/new-package'
YAML
cat >"$tmp/root/model.yaml" <<'YAML'
file_format: definition/2
imports:
  metrics: ['a.*']
YAML
cat >"$tmp/root.cue" <<CUE
package registry

publication: {schema_url: "$root", stability: "stable"}
registry: {
    metric_attribute_upgrade: "$new"
    metric_selectors: {
        providers: ["$branch"]
        patterns: ["a.*"]
    }
}
CUE
package_stock root stock
cue-native/read-metric-provider.sh --catalog "$tmp/branch-package" "$tmp/old-package" >"$tmp/branch.cue"
cue-native/read-attribute-upgrade.sh "$tmp/old-package" "$tmp/new-package" >"$tmp/upgrade.cue"
native check --skip-policies --cue-file "$tmp/upgrade.cue"
package_native native --cue-file "$tmp/upgrade.cue"
for artifact in manifest resolved; do
    "$cue" import -f -p registry -l actual: "$tmp/native/$artifact.yaml" -o "$tmp/actual.cue"
    "$cue" import -f -p registry -l expected: "$tmp/stock/$artifact.yaml" -o "$tmp/expected.cue"
    "$cue" export cue-native/testdata/package/cli-parity.cue "$tmp/actual.cue" "$tmp/expected.cue" -e parity >/dev/null
done
cat >"$tmp/assert.cue" <<CUE
package registry
actual: _
expected: _
decoded: [
    for m in actual.registry.metrics for use in m.attributes {
        name: m.name
        owner: actual.dependencies[m.provenance.source]
        attribute_owner: actual.dependencies[actual.attribute_catalog[use.base].provenance.source]
        level: use.requirement_level
        brief: actual.attribute_catalog[use.base].brief
        note: actual.attribute_catalog[use.base].note
        stability: actual.attribute_catalog[use.base].stability
        examples: actual.attribute_catalog[use.base].examples
    },
]
stockDecoded: [
    for m in expected.registry.metrics for use in m.attributes {
        name: m.name
        owner: expected.dependencies[m.provenance.source]
        attribute_owner: expected.dependencies[expected.attribute_catalog[use.base].provenance.source]
        level: use.requirement_level
        brief: expected.attribute_catalog[use.base].brief
        note: expected.attribute_catalog[use.base].note
        stability: expected.attribute_catalog[use.base].stability
        examples: expected.attribute_catalog[use.base].examples
    },
]
parity: true &
    (decoded == stockDecoded) &
    (actual.dependencies == expected.dependencies) &
    (actual.dependencies == ["$branch", "$new"]) &
    (len(actual.attribute_catalog) == 2) &
    ([for row in decoded {row.name}] == ["a.inherit", "a.override", "a.repeat"]) &
    ([for row in decoded {row.brief}] == ["Newer brief.", "Consumer brief.", "Newer brief."]) &
    ([for row in decoded {row.note}] == ["Newer note.", "Newer note.", "Newer note."]) &
    ([for row in decoded {row.level}] == ["required", "required", "required"]) &
    ([for row in decoded {row.owner}] == ["$branch", "$branch", "$branch"]) &
    ([for row in decoded {row.attribute_owner}] == ["$new", "$new", "$new"]) &
    ([for row in decoded {row.stability}] == ["stable", "stable", "stable"])
CUE
"$cue" export "$tmp/actual.cue" "$tmp/expected.cue" "$tmp/assert.cue" -e parity >/dev/null

# The stock source-branch path retains the old definition. Its packaged-branch
# path does not, and deliberately leaves old brief/note/examples in place.
# Our companion requires the original package, so assert both controls.
sed 's|branch"|branch-package"|' "$tmp/config.toml" >"$tmp/packaged-config.toml"
"$ref" --quiet --config "$tmp/packaged-config.toml" registry package --v2 --skip-policies \
    -r "$tmp/root" --resolved-registry-uri resolved.yaml -o "$tmp/stock-without-baseline"
"$cue" import -f -p registry -l expected: "$tmp/stock-without-baseline/resolved.yaml" -o "$tmp/expected.cue"
sed '/^parity:/,$d' "$tmp/assert.cue" >"$tmp/no-baseline.cue"
cat >>"$tmp/no-baseline.cue" <<'CUE'
parity: true &
    ([for row in stockDecoded {row.brief}] == ["Original brief.", "Consumer brief.", "Original brief."]) &
    ([for row in stockDecoded {row.note}] == ["Original note.", "Original note.", "Original note."])
CUE
"$cue" export "$tmp/actual.cue" "$tmp/expected.cue" "$tmp/no-baseline.cue" -e parity >/dev/null

# Having the original package is mandatory; no old copy should win quietly.
if package_native without-baseline >"$tmp/without-baseline.log" 2>&1; then
    echo 'CUE accepted the upgrade without its baseline companion' >&2; exit 1
fi
grep -F _upgradePinsMatch "$tmp/without-baseline.log" >/dev/null
test ! -e "$tmp/without-baseline"

# A newer major release is not a compatible selection.
sed 's|c/1.2.0|c/2.0.0|g' "$tmp/root.cue" >"$tmp/major-root.cue"
sed 's|c/1.2.0|c/2.0.0|g' "$tmp/upgrade.cue" >"$tmp/major.cue"
if "$fork" --quiet registry package --v2 --skip-policies --resolved-registry-uri resolved.yaml \
    --cue-file "$tmp/major-root.cue" --cue-file "$tmp/branch.cue" --cue-file "$tmp/major.cue" \
    -o "$tmp/incompatible" >"$tmp/incompatible.log" 2>&1; then
    echo 'CUE accepted an incompatible major release' >&2; exit 1
fi
grep -F sameMajor "$tmp/incompatible.log" >/dev/null
test ! -e "$tmp/incompatible"

cat >>"$tmp/new/model.yaml" <<'YAML'
    annotations:
      dependency_resolution:
        exclude: true
YAML
package_stock new excluded-package
sed -i "s|$tmp/new-package|$tmp/excluded-package|g" "$tmp/config.toml" "$tmp/root/manifest.yaml"
cue-native/read-attribute-upgrade.sh "$tmp/old-package" "$tmp/excluded-package" >"$tmp/excluded.cue"
if package_stock root refused-stock >"$tmp/refused-stock.log" 2>&1; then
    echo 'Stock accepted an excluded selected attribute' >&2
    exit 1
fi
if package_native refused-native --cue-file "$tmp/excluded.cue" >"$tmp/refused-native.log" 2>&1; then
    echo 'CUE accepted an excluded selected attribute' >&2
    exit 1
fi
for implementation in native stock; do
    grep -F c.attr "$tmp/refused-$implementation.log" >/dev/null
    test ! -e "$tmp/refused-$implementation/resolved.yaml"
done
# Pure model guard for omitted/empty fields, nested annotation ordering, and
# old wire-kind distinctions even when the numerical values are equal.
"$cue" export cue-native/registry.cue cue-native/testdata/attribute-upgrade-presence/presence.cue \
    -e rebindingPresence >"$tmp/rebind-presence.json"
"$cue" export cue-native/registry.cue cue-native/testdata/attribute-upgrade-presence/precision.cue \
    -e precision >"$tmp/rebind-precision.json"
python3 - "$tmp/rebind-presence.json" "$tmp/rebind-precision.json" <<'PYTHON'
from decimal import Decimal
import json
from pathlib import Path
import sys

presence, precision = (json.loads(Path(p).read_bytes(), parse_float=Decimal) for p in sys.argv[1:])
assert len(presence) == len(precision) == 5
assert [row.get("note") for row in presence] == ["Replacement note.", "", None, "Replacement note.", None]
assert "note" not in presence[2] and "note" not in presence[4]
assert presence[4]["annotations"] == {
    "code_generation": {"exclude": True}, "value": {"unbounded_size": False},
}
assert [row["examples"] for row in precision] == [9, Decimal("9007199254740993.0"), 9, 9007199254740993,
                                                [[Decimal("9007199254740993.0")]]]
assert [type(row["examples"]) for row in precision] == [int, Decimal, int, int, list]
assert type(precision[4]["examples"][0][0]) is Decimal
assert all(row["requirement_level"] == "required" and row["stability"] == "stable"
           and row["provenance"]["source"] == "https://example.test/leaf/1.1.0" for row in presence + precision)
PYTHON
printf '%s\n' 'CUE attribute upgrade: chosen-version provenance, per-field overrides, distinct catalog rows, exclusion refusal, and stock parity.'
