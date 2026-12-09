#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
cue_bin=${CUE:-cue}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/src"
model=cue-native/testdata/span-refinements/model.yaml
cp "$model" "$tmp/src/model.yaml"
url=https://example.com/spans/1.0.0
printf 'file_format: definition_manifest/2.0\nschema_url: %s\nstability: stable\n' "$url" >"$tmp/src/manifest.yaml"
stock_package() {
    "$stock" --quiet registry package --v2 --skip-policies --resolved-registry-uri resolved.yaml -r "$tmp/src" -o "$tmp/$1"
}
import_model() {
    "$cue_bin" export cue-native/registry.cue cue-native/import-v2.cue "$tmp/src/model.yaml" -l source: -e registry >"$tmp/model.json" &&
    "$cue_bin" import -f -p registry -l registry: "$tmp/model.json" -o "$tmp/model.cue" &&
    printf '\npublication: {schema_url: "%s", stability: "stable"}\n' "$url" >>"$tmp/model.cue"
}
native_package() {
    "$native" --quiet registry package --v2 --skip-policies --resolved-registry-uri resolved.yaml --cue-file "$tmp/model.cue" -o "$tmp/$1"
}
stock_package stock
import_model
native_package native
"$native" --quiet registry check --v2 --skip-policies --cue-file "$tmp/model.cue"
"$cue_bin" import -f -p registry -l expected: "$tmp/stock/resolved.yaml" -o "$tmp/expected.cue"
"$cue_bin" import -f -p registry -l actual: "$tmp/native/resolved.yaml" -o "$tmp/actual.cue"
"$cue_bin" export cue-native/testdata/scalars/package-oracle.cue "$tmp/expected.cue" "$tmp/actual.cue" -e parity >/dev/null
"$cue_bin" export "$tmp/native/resolved.yaml" >"$tmp/wire.json"
"$cue_bin" export cue-native/registry.cue "$tmp/model.cue" -e resolvedRegistry >"$tmp/semantic.json"
python3 - "$tmp" <<'PY'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
wire = json.loads((root / "wire.json").read_text())
model = json.loads((root / "semantic.json").read_text())
base, = [span for span in wire["registry"]["spans"] if span["type"] == "lab.request"]
refs = {r["id"]: r for r in wire["refinements"]["spans"]}
catalog = wire["attribute_catalog"]

def attributes(span):
    return {catalog[a["base"]]["key"]: (a, catalog[a["base"]]) for a in span["attributes"]}

assert base["name"]["templates"][0]["attributes"] == ["lab.route"]
assert base["name"]["templates"][0]["pattern"] == "GET {lab.route}/{lab.route} π"
assert base["name"]["templates"][0]["parts"][-1] == {"type": "literal", "value": " π"}
assert attributes(base)["lab.service"][0]["sampling_relevant"] is True
assert "lab.route" in attributes(base)
link, empty_link = base["links"]
assert (link["ref"], link["note"], empty_link["ref"]) == ("lab.peer", "Linked route.", "lab.peer")
assert [catalog[a["base"]]["key"] for a in link["attributes"]] == ["lab.service", "lab.route"]
assert "attributes" not in empty_link
assert all("sampling_relevant" not in a for a in link["attributes"])
link_route, link_row = attributes(link)["lab.route"]
assert link_route["requirement_level"] == "recommended"
assert link_row["note"] == "Link-only route note."
span_route, span_row = attributes(base)["lab.route"]
assert span_route["requirement_level"] == "opt_in"
assert "note" not in span_row
assert attributes(link)["lab.service"][1]["examples"] == ["edge"]
assert "requirement_level" not in model["span_link_declarations"]["lab.request"][0]["attributes"][0]
assert refs["lab.inherit"]["name"] == base["name"]
assert refs["lab.inherit"]["annotations"] == {"compatibility": {"policy_exceptions": ["span_missing"]}}
assert refs["lab.note_only"]["name"] == {"note": "Replacement note."}
assert set(attributes(refs["lab.note_only"])) == {"lab.service"}
assert all(refs[key]["links"] == base["links"] for key in ["lab.inherit", "lab.note_only", "lab.group_name"])
grouped = refs["lab.group_name"]
assert "note" not in grouped["name"]
assert grouped["name"]["templates"][0]["attributes"] == ["lab.method"]
assert set(attributes(grouped)) == {"lab.method", "lab.service"}
assert attributes(grouped)["lab.method"][0]["requirement_level"] == "required"
assert attributes(grouped)["lab.method"][0]["sampling_relevant"] is True
assert attributes(grouped)["lab.method"][1]["note"] == "Group member override."
assert attributes(grouped)["lab.service"][0]["sampling_relevant"] is False
assert all("requirement_level" not in row for row in [base, *refs.values()])
decl = model["refinements"]["spans"]["lab.group_name"]["declaration"]
assert decl["attributes"][0] == {"unref": "lab.route"}
assert decl["attributes"][1] == {"ref_group": "lab.http"}
PY

for variant in inherited-name removed-group unbound-base required-removal malformed-braces bad-parts refinement-target duplicate-link-key missing-link-key link-sampling; do
    case $variant in
        inherited-name) sed '/^    name: {note: Replacement note.}/d' "$model" >"$tmp/src/model.yaml" ;;
        removed-group) sed '/^      - ref_group: lab.http$/,+3d' "$model" >"$tmp/src/model.yaml" ;;
        unbound-base) sed 's@{lab.route}/{lab.route}@{lab.route}/{lab.method}@' "$model" >"$tmp/src/model.yaml" ;;
        required-removal) sed 's@unref: lab.route@unref: lab.service@' "$model" >"$tmp/src/model.yaml" ;;
        malformed-braces) sed 's@{lab.route}/{lab.route}@{{lab.route}}/{lab.route}@' "$model" >"$tmp/src/model.yaml" ;;
        bad-parts) sed 's@attribute: lab.method}@attribute: lab.route}@' "$model" >"$tmp/src/model.yaml" ;;
        refinement-target) sed 's/ref: lab.peer/ref: lab.group_name/' "$model" >"$tmp/src/model.yaml" ;;
        duplicate-link-key) sed '/^            note: Link-only route note.$/a\          - ref: lab.route' "$model" >"$tmp/src/model.yaml" ;;
        missing-link-key) sed 's/^          - ref: lab.route$/          - ref: lab.unknown/' "$model" >"$tmp/src/model.yaml" ;;
        link-sampling) sed '/^            note: Link-only route note.$/a\            sampling_relevant: false' "$model" >"$tmp/src/model.yaml" ;;
    esac
    if stock_package "stock-$variant" >"$tmp/stock-error" 2>&1; then
        echo "Stock unexpectedly accepted $variant" >&2
        exit 1
    fi
    # Preserve the source declaration at the import boundary so that the
    # package/check operation, not any test helper, runs the semantic gate.
    if ! import_model >"$tmp/import-error" 2>&1; then
        test "$variant" = link-sampling
        grep -Fq sampling_relevant "$tmp/import-error"
        continue
    fi
    if native_package "native-$variant" >"$tmp/native-error" 2>&1; then
        echo "Native unexpectedly accepted $variant" >&2
        exit 1
    fi
    case $variant in
        inherited-name) needle=lab.route; context=lab.note_only ;;
        removed-group) needle=lab.method; context=lab.group_name ;;
        unbound-base) needle=lab.method; context=lab.request ;;
        required-removal) needle=lab.service; context=required ;;
        refinement-target) needle=lab.group_name; context=lab.request ;;
        duplicate-link-key) needle=lab.peer; context=lab.request ;;
        missing-link-key) needle=lab.unknown; context=lab.request ;;
        *) needle=; context= ;;
    esac
    if [ -n "$needle" ]; then
        for log in "$tmp/stock-error" "$tmp/native-error"; do
            grep -Fq "$needle" "$log"
            grep -Fq "$context" "$log"
        done
    fi
    test ! -e "$tmp/native-$variant/resolved.yaml"
    test ! -e "$tmp/stock-$variant/resolved.yaml"
done
printf '%s\n' 'Span/link parity: effective name and attribute scopes, inherited ordered links, and fail-closed local target validation.'
