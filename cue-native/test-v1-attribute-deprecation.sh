#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
module="$PWD/cue-native"
cue=${CUE:-cue}
stock=${WEAVER:-weaver}
semconv=${WEAVER_SEMCONV_V140:?pinned OpenTelemetry semantic conventions checkout required}
test "$("$stock" --version)" = 'weaver 0.29.0'
test "$(git -C "$semconv" rev-parse HEAD)" = 7fe537301d17919af7d7eb65b32e9be35da2c497
test "$(git -C "$semconv" rev-parse 'HEAD^{tree}')" = 05a67b5cf42f44deeea293450ec12c0edc0d5706
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
mkdir -p "$tmp/android/deprecated"
git -C "$semconv" show HEAD:model/android/registry.yaml >"$tmp/android/registry.yaml"
git -C "$semconv" show HEAD:model/android/deprecated/registry-deprecated.yaml >"$tmp/android/deprecated/registry-deprecated.yaml"
(
    cd "$tmp/android"
    sha256sum -c <<'SHA'
d420444c93ad50922a6dfc5fd68ea59daa63dae507e1902978781856f8177062  registry.yaml
8757c55541aa214bcbaaec00de5d59697b60dcd8dccacf2a31f05ea04b65a766  deprecated/registry-deprecated.yaml
SHA
)
cat >"$tmp/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://legacy-deprecation.example/schemas/1.0.0
stability: development
YAML
cat >"$tmp/publication.cue" <<'CUE'
package registry
publication: {
    schema_url: "https://legacy-deprecation.example/schemas/1.0.0"
    stability: "development"
}
CUE
printf '# isolated config\n' >"$tmp/config.toml"
qualify() {
    lane=$1
    shift
    cp "$tmp/manifest.yaml" "$tmp/$lane/manifest.yaml"
    CUE="$cue" "$module/import-mixed.sh" --with-sources "$@" >"$tmp/$lane-import.cue"
    "$stock" --quiet --config "$tmp/config.toml" registry package -r "$tmp/$lane" --v2 --skip-policies \
        --resolved-registry-uri resolved.yaml -o "$tmp/$lane-stock"
    CUE="$cue" "$module/package.sh" "$tmp/$lane-native" "$tmp/$lane-import.cue" "$tmp/publication.cue"
    "$cue" export "$tmp/$lane-stock/resolved.yaml" >"$tmp/$lane-stock.json"
    "$cue" export "$tmp/$lane-native/resolved.yaml" >"$tmp/$lane-native.json"
    for file in "$@"; do
        "$cue" export "$file" >"$file.json"
    done
    "$cue" export "$tmp/$lane-import.cue" -e mixedInputSources >"$tmp/$lane-sidecar.json"
    if [ -n "${WEAVER_CLI:-}" ]; then
        "$WEAVER_CLI" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies \
            --diagnostic-format json --cue-file "$tmp/$lane-import.cue" --cue-file "$tmp/publication.cue" \
            --resolved-registry-uri resolved.yaml -o "$tmp/$lane-cli"
        "$cue" export "$tmp/$lane-cli/resolved.yaml" >"$tmp/$lane-cli.json"
    fi
    python3 - "$tmp" "$lane" "$@" <<'PY'
import json
from pathlib import Path
import sys
root, lane, *files = sys.argv[1:]
root = Path(root)
def read(name):
    return json.loads((root / name).read_text())
expected = read(f"{lane}-stock.json")
assert read(f"{lane}-native.json") == expected, (read(f"{lane}-native.json"), expected)
if (root / f"{lane}-cli.json").exists():
    assert read(f"{lane}-cli.json") == expected
assert read(f"{lane}-sidecar.json") == [
    {"path": file, "definition": read(file + ".json")} for file in files
]
assert not expected["registry"].get("attribute_groups")
catalog = expected["attribute_catalog"]
attrs = {catalog[i]["key"]: catalog[i] for i in expected["registry"]["attributes"]}
if lane == "android":
    assert set(attrs) == {"android.state", "android.app.state", "android.os.api_level"}
    assert attrs["android.state"]["deprecated"] == {
        "reason": "renamed",
        "renamed_to": "android.app.state",
        "note": "Replaced by `android.app.state`.",
    }
    assert attrs["android.state"]["type"] == attrs["android.app.state"]["type"]
    assert "deprecated" not in attrs["android.app.state"]
else:
    assert attrs["lab.old"]["deprecated"] == {
        "reason": "renamed", "renamed_to": "lab.current", "note": "Use current.\n"
    }
    assert attrs["lab.old"]["stability"] == "release_candidate"
    assert attrs["lab.obsolete"]["deprecated"] == {"reason": "obsoleted", "note": "Obsoleted."}
    assert attrs["lab.unclassified"]["deprecated"] == {
        "reason": "uncategorized", "note": "Uncategorized."
    }
    assert "deprecated" not in attrs["lab.current"]
PY
}
qualify android "$tmp/android/registry.yaml" "$tmp/android/deprecated/registry-deprecated.yaml"
mkdir "$tmp/control"
cat >"$tmp/control/registry.yaml" <<'YAML'
groups:
  - id: registry.lab
    type: attribute_group
    brief: Attribute deprecation fixture.
    attributes:
      - id: lab.old
        type: string
        stability: release_candidate
        brief: Old attribute.
        examples: ["old"]
        deprecated:
          reason: renamed
          renamed_to: lab.current
          note: |
            Use current.
      - id: lab.current
        type: string
        stability: stable
        brief: Current attribute.
        examples: ["current"]
      - id: lab.obsolete
        type: int
        stability: development
        brief: Obsolete attribute.
        deprecated: {reason: obsoleted}
      - id: lab.unclassified
        type: int
        stability: development
        brief: Unclassified attribute.
        deprecated: {reason: uncategorized}
YAML
qualify control "$tmp/control/registry.yaml"

refused() {
    lane=$1
    pattern=$2
    sed "$3" "$tmp/control/registry.yaml" >"$tmp/$lane.yaml"
    if CUE="$cue" "$module/import-mixed.sh" --with-sources "$tmp/$lane.yaml" >"$tmp/out" 2>"$tmp/err"; then
        echo "Unexpected deprecation acceptance: $lane" >&2
        exit 1
    fi
    test ! -s "$tmp/out"
    grep -F "$pattern" "$tmp/err" >/dev/null || { cat "$tmp/err" >&2; return 1; }
}
refused shorthand 'deprecated: conflicting values' 's/{reason: obsoleted}/"Old explanation."/'
refused unknown 'deprecated.reason: conflicting values' 's/reason: renamed/reason: unknowable/'
refused wrong-field 'silently_discard: field not allowed' 's/renamed_to: lab.current/renamed_to: lab.current\n          silently_discard: yes/'
refused missing-target 'but no attribute lab.missing is defined' 's/renamed_to: lab.current/renamed_to: lab.missing/'
refused self-target 'Attribute lab.old is renamed to itself' 's/renamed_to: lab.current/renamed_to: lab.old/'

# Do not coerce the legacy text shorthand to "uncategorized": pinned stock
# emits a different wire reason for V1 attribute declarations. This
# conversion remains a known boundary rather than a lossy success.
mkdir "$tmp/legacy-source"
cp "$tmp/shorthand.yaml" "$tmp/legacy-source/registry.yaml"
cp "$tmp/manifest.yaml" "$tmp/legacy-source/manifest.yaml"
"$stock" --quiet --config "$tmp/config.toml" registry package -r "$tmp/legacy-source" \
    --v2 --skip-policies --diagnostic-format json --resolved-registry-uri resolved.yaml \
    -o "$tmp/legacy-stock" >"$tmp/legacy.stdout" 2>"$tmp/legacy.diagnostics"
"$cue" export "$tmp/legacy-stock/resolved.yaml" -e attribute_catalog >"$tmp/legacy-attrs.json"
python3 - "$tmp/legacy-attrs.json" <<'PYLEGACY'
import json
import sys
with open(sys.argv[1]) as f:
    field, = [a for a in json.load(f) if a["key"] == "lab.obsolete"]
assert field["deprecated"] == {"reason": "unspecified", "note": "Old explanation."}
PYLEGACY
printf '%s\n' 'Exact stock package and unchanged authored V1 deprecation shapes verified.'
