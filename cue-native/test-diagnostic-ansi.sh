#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export TERM=dumb NO_COLOR=1
mkdir "$tmp/registry" "$tmp/warning"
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
cat >"$tmp/warning/model.yaml" <<'YAML'
file_format: definition/2
imports:
  events: ['missing.*']
YAML
cat >"$tmp/empty.rego" <<'REGO'
package after_resolution

import rego.v1

deny contains {"id": "no_context", "message": "No context supplied.", "level": "violation"}
REGO
cat >"$tmp/complex.rego" <<'REGO'
package after_resolution

import rego.v1

deny contains {"id": "complex", "message": "Nested context supplied.", "level": "violation",
               "context": {"object": {"b": null, "a": 7}, "array": ["text", true, 0.00000001],
                           "mixed": 1.25, "small": 0.00000001, "null": null,
                           "text": "single line", "nested_text": {"key": "é\n\"quoted\""}}}
REGO

cat >"$tmp/scalar.rego" <<'REGO'
package after_resolution

import rego.v1

deny contains {"id": "scalar", "message": "Scalar context supplied.", "level": "violation",
               "context": 17}
REGO

compare() {
    label=$1
    expected=$2
    shift 2
    for side in stock native; do
        case "$side" in
            stock) bin=$stock ;;
            native) bin=$native ;;
        esac
        code=0
        "$bin" --quiet registry check "$@" >"$tmp/$side-$label.out" 2>"$tmp/$side-$label.err" || code=$?
        test "$code" -eq "$expected"
    done
    for part in out err; do
        cmp "$tmp/stock-$label.$part" "$tmp/native-$label.$part"
    done
}
compare default 1 --skip-policies -r "$tmp/absent" --diagnostic-template "$tmp/nonexistent"
compare stdout 1 --skip-policies -r "$tmp/absent" --diagnostic-template "$tmp/nonexistent" \
    --diagnostic-format ansi --diagnostic-stdout
compare warning 0 --v2 --skip-policies -r "$tmp/warning" --diagnostic-template "$tmp/nonexistent" \
    --diagnostic-format ansi --diagnostic-stdout
compare policy 1 --v2 -r "$tmp/registry" -p tests/v2_check/after_resolution_error.rego \
    --diagnostic-template "$tmp/nonexistent" --diagnostic-format ansi --diagnostic-stdout
compare empty-context 1 --v2 -r "$tmp/registry" -p "$tmp/empty.rego" \
    --diagnostic-template "$tmp/nonexistent" --diagnostic-format ansi --diagnostic-stdout
compare complex-context 1 --v2 -r "$tmp/registry" -p "$tmp/complex.rego" \
    --diagnostic-template "$tmp/nonexistent" --diagnostic-format ansi --diagnostic-stdout

# This shape is legal for the policy, but stock's template cannot iterate it.
# Preserve the legacy renderer's failure rather than emitting half a report.
compare scalar-context 1 --v2 -r "$tmp/registry" -p "$tmp/scalar.rego" \
    --diagnostic-template "$tmp/nonexistent" --diagnostic-format ansi --diagnostic-stdout
test ! -s "$tmp/native-scalar-context.out"

test ! -s "$tmp/native-default.out"
test ! -s "$tmp/native-stdout.err"
cmp "$tmp/native-default.err" "$tmp/native-stdout.out"
python3 - "$tmp" <<'PY'
from pathlib import Path
import sys

root = Path(sys.argv[1])
def read(name):
    return (root / f"native-{name}.out").read_text()

assert read("stdout").startswith("\n\x1b[31m\x1b[1mDiagnostic report\x1b[0m\x1b[0m:\n\n")
assert read("warning").count("⚠") == 2
assert "\x1b[32m\x1b[1msemconv_attribute" in read("policy")
assert "  - Context   : \n    - attr : \x1b[36mmy.attr" in read("policy")
assert "  - Context   : \n  - Provenance:" in read("empty-context")
assert '{"a": 7, "b": none}' in read("complex-context")
assert '["text", true, 1e-8]' in read("complex-context")
assert "small : \x1b[36m0.00000001" in read("complex-context")
assert "null : \x1b[36mnone" in read("complex-context")
assert "text : \x1b[36msingle line" in read("complex-context")
assert r'{"key": "é\n\"quoted\""}' in read("complex-context")
PY

for side in stock native; do
    case "$side" in
        stock) bin=$stock ;;
        native) bin=$native ;;
    esac
    "$bin" --quiet diagnostic init ansi -t "$tmp/$side-init"
done
diff -ru "$tmp/stock-init" "$tmp/native-init"
test -f "$tmp/native-init/ansi/errors.txt.j2"
printf '%s\n' 'Custom diagnostic count: {{ ctx | length }}' >"$tmp/native-init/ansi/errors.txt.j2"
compare override 1 --skip-policies -r "$tmp/absent" --diagnostic-format ansi \
    --diagnostic-template "$tmp/native-init" --diagnostic-stdout
grep -Fx 'Custom diagnostic count: 1' "$tmp/native-override.out" >/dev/null
printf '%s\n' 'Bundled ANSI diagnostics: stock streams, colors, policy contexts, and custom override.'
