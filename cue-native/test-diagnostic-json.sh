#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
missing="$tmp/<absent>&'registry"
empty_templates="$tmp/no-templates"
mkdir "$tmp/registry" "$tmp/with-warning"
cat >"$tmp/with-warning/model.yaml" <<'YAML'
file_format: definition/2
imports:
  events: ['missing.*']
YAML
cat >"$tmp/registry/model.yaml" <<'YAML'
file_format: definition/2
attributes:
  - key: my.attr
    type: string
    brief: A test attribute.
    stability: stable
metrics:
  - name: my.metric
    instrument: histogram
    unit: s
    stability: stable
    brief: Duration of a test operation.
    requirement_level: recommended
    attributes:
      - ref: my.attr
        requirement_level: required
YAML
compare_error() {
    label=$1
    shift
    for side in stock native; do
        case "$side" in
            stock) bin=$stock ;;
            native) bin=$native ;;
        esac
        code=0
        "$bin" --quiet registry check "$@" >"$tmp/$side-$label.out" 2>"$tmp/$side-$label.err" || code=$?
        test "$code" -ne 0
        printf '%s\n' "$code" >"$tmp/$side-$label.status"
    done
    for part in out err status; do
        cmp "$tmp/stock-$label.$part" "$tmp/native-$label.$part"
    done
}
compare_error stdout --skip-policies -r "$missing" --diagnostic-format json --diagnostic-template "$empty_templates" --diagnostic-stdout
compare_error stderr --skip-policies -r "$missing" --diagnostic-format json --diagnostic-template "$empty_templates" --diagnostic-stdout=false
compare_error uppercase --skip-policies -r "$missing" --diagnostic-format JSON --diagnostic-template "$empty_templates" --diagnostic-stdout
compare_error policy --v2=true -r "$tmp/registry" -p tests/v2_check/after_resolution_error.rego \
    --diagnostic-format json --diagnostic-template "$empty_templates" --diagnostic-stdout
for side in stock native; do
    case "$side" in
        stock) bin=$stock ;;
        native) bin=$native ;;
    esac
    "$bin" --quiet registry check --v2 --skip-policies -r "$tmp/with-warning" \
        --diagnostic-format json --diagnostic-template "$empty_templates" --diagnostic-stdout \
        >"$tmp/$side-warning.out" 2>"$tmp/$side-warning.err"
done
cmp "$tmp/stock-warning.out" "$tmp/native-warning.out"
cmp "$tmp/stock-warning.err" "$tmp/native-warning.err"
test ! -s "$tmp/native-stdout.err"
test ! -s "$tmp/native-stderr.out"
cmp "$tmp/native-stdout.out" "$tmp/native-stderr.err"
python3 - "$tmp" "$missing" <<'PY'
import json
import sys
from pathlib import Path

root, missing = Path(sys.argv[1]), sys.argv[2]
stdout = (root / "native-stdout.out").read_text()
uppercase = (root / "native-uppercase.out").read_text()
for escape in (r"\u003c", r"\u003e", r"\u0026", r"\u0027"):
    assert escape in stdout and escape not in uppercase
assert missing in json.loads(stdout)[0]["diagnostic"]["message"]
warnings = json.loads((root / "native-warning.out").read_text())
assert any(item["diagnostic"]["severity"] == "Warning"
           and item["error"].get("UnmatchedImport") == {"pattern": "missing.*", "signal": "events"}
           for item in warnings)
policy = json.loads((root / "native-policy.out").read_text())
assert any("Invalid case" in item["diagnostic"]["message"] or "my.attr" in str(item["error"])
           for item in policy)
PY
for side in stock native; do
    case "$side" in
        stock) bin=$stock ;;
        native) bin=$native ;;
    esac
    "$bin" --quiet diagnostic init json -t "$tmp/$side-init"
done
diff -ru "$tmp/stock-init" "$tmp/native-init"
test -f "$tmp/native-init/json/errors.json.j2"
printf '%s\n' '{"custom_diagnostic_count": {{ ctx | length }}}' >"$tmp/native-init/json/errors.json.j2"
compare_error override --skip-policies -r "$missing" --diagnostic-format json --diagnostic-template "$tmp/native-init" --diagnostic-stdout
grep -Fx '{"custom_diagnostic_count": 1}' "$tmp/native-override.out" >/dev/null
printf '%s\n' 'Bundled JSON diagnostics: exact stock rendering, exit and streams, policy errors, and custom override.'
