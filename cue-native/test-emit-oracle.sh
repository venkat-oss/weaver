#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
cue_bin=${CUE:-cue}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/registry"
: >"$tmp/config.toml"
cat >"$tmp/registry/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://example.test/emit/1.0.0
stability: stable
YAML
cat >"$tmp/registry/model.yaml" <<'YAML'
file_format: definition/2
attributes:
  - key: lab.route
    type: string
    stability: stable
    brief: Canonical route.
    examples: [canonical]
  - key: lab.extra
    type: int
    stability: stable
    brief: Exact large integer.
    examples: [9007199254740993]
metrics:
  - name: lab.request.duration
    instrument: histogram
    unit: s
    stability: stable
    brief: Example request duration.
    requirement_level: recommended
    attributes:
      - ref: lab.extra
        requirement_level: required
events:
  - name: lab.request
    stability: stable
    brief: Base event.
    requirement_level: opt_in
    attributes:
      - ref: lab.route
        requirement_level: recommended
        examples: [override, second]
event_refinements:
  - id: lab.request.special
    ref: lab.request
    attributes:
      - ref: lab.extra
YAML
emit() {
    # Stdout uses the SDK's local exporter, without opening an OTLP connection.
    "$stock" --quiet --config "$tmp/config.toml" registry emit --v2 --skip-policies \
        --stdout --diagnostic-format json -r "$tmp/registry" \
        >"$tmp/$1.stdout" 2>"$tmp/$1.diagnostics"
}
emit valid
"$cue_bin" export cue-native/registry.cue cue-native/import-v2.cue \
    "$tmp/registry/model.yaml" -l source: -e registry >"$tmp/authoring.json"
"$cue_bin" import -p registry -l registry: "$tmp/authoring.json" -o "$tmp/authoring.cue"
cat >"$tmp/publication.cue" <<'CUE'
package registry

publication: schema_url: "https://example.test/emit/1.0.0"
CUE
cat >"$tmp/missing.cue" <<'CUE'
package registry

registry: events: "lab.request": attributes: "lab.absent": requirement_level: "required"
CUE
native_emit() {
    case_name=$1
    shift
    "$native" --quiet --config "$tmp/config.toml" registry emit \
        --stdout --diagnostic-format json --cue-file "$tmp/authoring.cue" \
        --cue-file "$tmp/publication.cue" "$@" \
        >"$tmp/$case_name.stdout" 2>"$tmp/$case_name.diagnostics"
}
native_emit native-valid --v2 --skip-policies
native_denied() {
    denied_case=$1
    diagnostic=$2
    shift 2
    if native_emit "$denied_case" "$@"; then
        echo "CUE registry emit unexpectedly accepted $denied_case" >&2
        exit 1
    fi
    test ! -s "$tmp/$denied_case.stdout"
    grep -F -- "$diagnostic" "$tmp/$denied_case.diagnostics" >/dev/null
}
native_denied native-unresolved lab.absent --v2 --skip-policies --cue-file "$tmp/missing.cue"
native_denied native-v1 'require --v2' --skip-policies
native_denied native-unreferenced "does not support --include-unreferenced" --v2 --skip-policies --include-unreferenced
native_denied native-policy 'cannot enforce Weaver policies' --v2
cat >"$tmp/policy.cue" <<'CUE'
package registry

packagePolicy: forbidden_required_metric_attributes: "lab.extra": true
CUE
native_denied native-policy-violation forbidden_required_metric_attribute --v2 \
    --cue-policy-file "$tmp/policy.cue"
directory_emit() {
    case_name=$1
    config_file=$2
    shift 2
    "$native" --quiet --config "$config_file" registry emit --cue-local-directory \
        --diagnostic-format json "$@" >"$tmp/$case_name.stdout" 2>"$tmp/$case_name.diagnostics"
}
directory_emit native-directory "$tmp/config.toml" --v2 --skip-policies --stdout -r "$tmp/registry"
directory_denied() {
    case_name=$1
    diagnostic=$2
    shift 2
    if directory_emit "$case_name" "$@"; then
        echo "CUE directory emit unexpectedly accepted $case_name" >&2
        exit 1
    fi
    test ! -s "$tmp/$case_name.stdout"
    grep -F -- "$diagnostic" "$tmp/$case_name.diagnostics" >/dev/null
}
directory_denied directory-policy 'explicit --skip-policies' "$tmp/config.toml" \
    --v2 --stdout -r "$tmp/registry"
directory_denied directory-without-stdout 'explicit --stdout' "$tmp/config.toml" \
    --v2 --skip-policies -r "$tmp/registry"
directory_denied directory-remote 'explicit -r with a flat local directory' "$tmp/config.toml" \
    --v2 --skip-policies --stdout -r "https://example.invalid/model.tar.gz"
cat >"$tmp/endpoint.toml" <<'TOML'
[emit]
endpoint = "http://127.0.0.1:1"
TOML
directory_denied directory-config-endpoint 'no OTLP endpoint' "$tmp/endpoint.toml" \
    --v2 --skip-policies --stdout -r "$tmp/registry"
cp "$tmp/policy.cue" "$tmp/registry/registry-policy.cue"
directory_denied directory-sidecar 'does not accept a registry-policy.cue sidecar' "$tmp/config.toml" \
    --v2 --skip-policies --stdout -r "$tmp/registry"
rm "$tmp/registry/registry-policy.cue"
# A failure to build the base event must not emit even a partial log.
sed 's/ref: lab.route/ref: lab.absent/' "$tmp/registry/model.yaml" >"$tmp/invalid.yaml"
mv "$tmp/invalid.yaml" "$tmp/registry/model.yaml"
if emit invalid; then
    echo "stock registry emit accepted an unresolved event attribute" >&2
    exit 1
fi
test ! -s "$tmp/invalid.stdout"
directory_denied directory-invalid lab.absent "$tmp/config.toml" \
    --v2 --skip-policies --stdout -r "$tmp/registry"

python3 - "$tmp" <<'PY'
import json
import re
import sys
from pathlib import Path

root = Path(sys.argv[1])
# Ignore SDK resource metadata, timestamps, and instance IDs. Assert one
# base record, not one per resolution/refinement row, and its selected value.
for case in ("valid", "native-valid", "native-directory"):
    output = (root / (case + ".stdout")).read_text()
    records = re.split(r"(?m)^Log #[0-9]+\s*$", output)
    assert len(records) == 2, output
    metric = re.split(r"(?m)^Metric #[0-9]+\s*$", records[0])
    assert len(metric) == 2, output
    for field, value in (
        ("Name", "lab.request.duration"),
        ("Unit", "s"),
        ("Type", "Histogram"),
        ("Count", "1"),
        ("Sum", "1.0"),
        ("lab.extra", "9007199254740993"),
    ):
        assert re.search(rf"(?m)\b{re.escape(field)}\s*:\s*{re.escape(value)}$", metric[1]), metric[1]
    record = records[1]
    assert 'EventName: "lab.request"' in record, record
    assert 'SeverityNumber: Info' in record, record
    assert 'Body: String(Owned("lab.request"))' in record, record
    attributes = [line.strip() for line in record.splitlines() if line.strip().startswith("->")]
    assert attributes == ['->  lab.route: String(Owned("override"))'], record
directory_warnings = (root / "native-directory.diagnostics").read_text()
assert "model.yaml" in directory_warnings and "UnstableFileFormat" in directory_warnings
diagnostics = json.loads((root / "invalid.diagnostics").read_text())
refs = [entry["error"].get("Resolver", {}).get("UnresolvedAttributeRef", {})
        for entry in diagnostics]
assert any(ref.get("attribute_ref") == "lab.absent" and ref.get("group_id") == "event.lab.request"
           for ref in refs), diagnostics
PY
