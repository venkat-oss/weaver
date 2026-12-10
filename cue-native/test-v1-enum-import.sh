#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
cue=${CUE:-cue}
stock=${WEAVER:-weaver}
"$stock" --version | grep -Fx 'weaver 0.29.0' >/dev/null
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
printf '# isolated config\n' >"$tmp/config.toml"

oracle() {
    lane=$1
    filename=$2
    dir="$tmp/$lane-source"
    mkdir "$dir"
    cp "$filename" "$dir/registry.yaml"
    "$stock" --quiet --config "$tmp/config.toml" registry resolve -r "$dir" --v2=false \
        --skip-policies --format json >"$tmp/$lane-stock.json"
    "$cue" export "$dir/registry.yaml" >"$tmp/$lane-source.json"
    CUE="$cue" cue-native/import-mixed.sh --with-sources "$dir/registry.yaml" >"$tmp/$lane.cue"
    "$cue" export "$tmp/$lane.cue" -e mixedInputSources >"$tmp/$lane-sidecar.json"
    "$cue" export cue-native/registry.cue "$tmp/$lane.cue" -e resolvedRegistry >"$tmp/$lane-native.json"
    cat >"$dir/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://legacy-enum.example/schemas/1.0.0
stability: development
YAML
    cat >"$tmp/publication.cue" <<'CUE'
package registry
publication: {
    schema_url: "https://legacy-enum.example/schemas/1.0.0"
    stability: "development"
}
CUE
    "$stock" --quiet --config "$tmp/config.toml" registry package -r "$dir" --v2 --skip-policies \
        --resolved-registry-uri resolved.yaml -o "$tmp/$lane-stock"
    CUE="$cue" cue-native/package.sh "$tmp/$lane-native" "$tmp/$lane.cue" "$tmp/publication.cue"
    "$cue" import -f -p registry -l actual: "$tmp/$lane-native/resolved.yaml" -o "$tmp/actual.cue"
    "$cue" import -f -p registry -l expected: "$tmp/$lane-stock/resolved.yaml" -o "$tmp/expected.cue"
    "$cue" export cue-native/testdata/scalars/package-oracle.cue "$tmp/actual.cue" "$tmp/expected.cue" \
        -e parity >/dev/null
    if [ -n "${WEAVER_CLI:-}" ]; then
        "$WEAVER_CLI" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies \
            --diagnostic-format json --cue-file "$tmp/$lane.cue" --cue-file "$tmp/publication.cue" \
            --resolved-registry-uri resolved.yaml -o "$tmp/$lane-cli"
        "$cue" import -f -p registry -l actual: "$tmp/$lane-cli/resolved.yaml" -o "$tmp/actual.cue"
        "$cue" export cue-native/testdata/scalars/package-oracle.cue "$tmp/actual.cue" "$tmp/expected.cue" \
            -e parity >/dev/null
    fi
}

cat >"$tmp/synthetic.yaml" <<'YAML'
groups:
  - id: registry.lab
    type: attribute_group
    brief: Fixture group without group-level stability.
    attributes:
      - id: lab.choice
        type:
          members:
            - id: implicit
              stability: development
            - id: explicit
              value: explicit
              stability: development
            - id: toggled_off
              value: false
              stability: development
              annotations: {code_generation: {exclude: false}}
            - id: zero
              value: 0
              stability: development
            - id: exact
              value: 9007199254740993
              stability: development
              deprecated: {reason: obsoleted, note: "Retained for compatibility."}
        stability: development
        brief: Test omission and exact typed scalar values.
YAML
oracle synthetic "$tmp/synthetic.yaml"

if test -n "${WEAVER_SEMCONV_V140:-}"; then
    authentic="$WEAVER_SEMCONV_V140/model/cicd/registry.yaml"
    actual=$(sha256sum "$authentic")
    test "${actual%% *}" = 78d49aad635b0838c005807314ecf85d8d32f665cba826824b114bf3198df197
    oracle cicd "$authentic"
    if CUE="$cue" cue-native/import-mixed.sh "$authentic" >"$tmp/plain" 2>"$tmp/plain.stderr"; then
        printf '%s\n' 'Plain import dropped the original wrapper display_name.' >&2
        exit 1
    fi
    test ! -s "$tmp/plain"
    grep -F 'V1 attribute group display_name is source-only; rerun with --with-sources' "$tmp/plain.stderr" >/dev/null
else
    printf '%s\n' 'Pinned downstream untouched CICD oracle not run: set WEAVER_SEMCONV_V140.' >&2
fi

python3 - "$tmp" <<'PY'
import json
from pathlib import Path
import sys

tmp = Path(sys.argv[1])


def read(lane, suffix):
    return json.loads((tmp / f"{lane}-{suffix}.json").read_text())


def compare(lane):
    stock = read(lane, "stock")
    model = read(lane, "native")
    source = read(lane, "source")
    assert read(lane, "sidecar") == [
        {"path": str(tmp / f"{lane}-source" / "registry.yaml"), "definition": source},
    ]
    local = model["attributes"]["local"]
    source_attrs = {a["id"]: a for g in source["groups"] for a in g["attributes"]}
    stock_attrs = {a["name"]: a for g in stock["groups"] for a in g["attributes"]}
    assert set(local) == set(source_attrs) == set(stock_attrs)
    for key, value in local.items():
        wanted = {f: stock_attrs[key][f] for f in ("type", "stability", "brief", "note", "examples")
                  if f in stock_attrs[key]}
        assert value == wanted, (key, value, wanted)
        if isinstance(value["type"], dict):
            members = source_attrs[key]["type"]["members"]
            explicit = {m["id"]: m["value"] for m in members if "value" in m}
            assert model["explicit_enum_values"][key] == explicit
            # JSON encoding also compares bool against int without Python's bool==int coercion.
            assert json.dumps(value["type"], sort_keys=True) == json.dumps(wanted["type"], sort_keys=True)
    return source, model


source, model = compare("synthetic")
members = model["attributes"]["local"]["lab.choice"]["type"]["members"]
assert [(m["id"], m["value"]) for m in members] == [
    ("implicit", "implicit"), ("explicit", "explicit"), ("toggled_off", False),
    ("zero", 0), ("exact", 9007199254740993),
]
assert "value" not in source["groups"][0]["attributes"][0]["type"]["members"][0]
assert "implicit" not in model["explicit_enum_values"]["lab.choice"]
assert members[2]["value"] is False and type(members[3]["value"]) is int
assert members[2]["annotations"] == {"code_generation": {"exclude": False}}
assert members[4]["deprecated"] == {"reason": "obsoleted", "note": "Retained for compatibility."}
if (tmp / "cicd-stock.json").exists():
    source, model = compare("cicd")
    (group,) = source["groups"]
    assert group["id"] == "registry.cicd.pipeline" and "stability" not in group
    assert group["display_name"] == "CI/CD Pipeline Attributes"
    local = model["attributes"]["local"]
    assert len(local) == 16
    action = local["cicd.pipeline.action.name"]["type"]["members"]
    assert [(m["id"], m["value"], m["stability"]) for m in action] == [
        ("build", "BUILD", "development"), ("run", "RUN", "development"), ("sync", "SYNC", "development"),
    ]
    worker = local["cicd.worker.state"]["type"]["members"]
    assert worker[0]["id"] == "available" and "conditions" in worker[0]["note"]
    assert local["cicd.worker.state"]["examples"] == ["idle", "busy", "down"]
PY

reject() {
    if CUE="$cue" cue-native/import-mixed.sh "$1" >"$tmp/refused" 2>"$tmp/refused.stderr"; then
        printf 'Unsupported enum declaration was accepted: %s\n' "$1" >&2
        exit 1
    fi
    test ! -s "$tmp/refused"
}
# Reject unsupported metadata and nonrepresentable values instead of dropping them.
sed 's/code_generation: {exclude: false}/unknown_v1_annotation: true/' "$tmp/synthetic.yaml" >"$tmp/annotations.yaml"
reject "$tmp/annotations.yaml"
sed 's/value: 9007199254740993/value: {structured: true}/' "$tmp/synthetic.yaml" >"$tmp/value.yaml"
reject "$tmp/value.yaml"
sed 's/- id: explicit/- id: implicit/' "$tmp/synthetic.yaml" >"$tmp/duplicate.yaml"
reject "$tmp/duplicate.yaml"
printf '%s\n' 'Legacy enum import: ordered stock values and metadata, authored presence, exact scalars, and refusal verified.'
