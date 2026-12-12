#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
module=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
stock=${WEAVER:-weaver}
cli=${WEAVER_CLI:-"$module/../target/debug/weaver"}
cue=${CUE:-cue}
test "$("$stock" --version)" = "weaver 0.29.0"
case "${1:-}" in
  ''|--projection-only) ;;
  *) echo "usage: $0 [--projection-only]" >&2; exit 2 ;;
esac
printf '[resolve.schema_url_overrides]\n' >"$tmp/config.toml"
url() { printf 'https://shared-mixed.example/%s/1.0.0' "$1"; }
init() {
    init_name=$1
    shift
    mkdir "$tmp/$init_name"
    printf '"%s" = "%s"\n' "$(url "$init_name")" "$tmp/$init_name-pkg" >>"$tmp/config.toml"
    {
        printf 'file_format: definition_manifest/2.0\nschema_url: %s\nstability: stable\n' "$(url "$init_name")"
        if [ "$#" -gt 0 ]; then
            printf 'dependencies:\n'
            for dep; do
                printf '  - schema_url: %s\n    registry_path: "%s"\n' "$(url "$dep")" "$tmp/$dep-pkg"
            done
        fi
    } >"$tmp/$init_name/manifest.yaml"
}
pkg() {
    "$stock" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies         --diagnostic-format json --diagnostic-stdout --resolved-registry-uri resolved.yaml         -r "$tmp/$1" -o "$tmp/$1-pkg" >"$tmp/$1-diag.json"
}
init leaf
cat >"$tmp/leaf/model.yaml" <<'YAML'
file_format: definition/2
attributes:
  - key: lab.code
    type: int
    brief: One exact attribute in the common leaf.
    stability: stable
    examples: [9007199254740993]
metrics:
  - name: lab.counter
    brief: Count signals.
    stability: stable
    instrument: counter
    unit: "{call}"
    attributes:
      - ref: lab.code
        requirement_level: required
events:
  - name: lab.event
    brief: Event.
    stability: stable
    attributes:
      - ref: lab.code
        requirement_level:
          opt_in: A separate binding rationale.
YAML
pkg leaf
for kind in metrics events; do
    relay="relay-$kind"
    init "$relay" leaf
    printf "file_format: definition/2\nimports:\n  %s: ['lab.*']\n" "$kind" >"$tmp/$relay/model.yaml"
    pkg "$relay"
    CUE="$cue" "$module/read-mixed-relay.sh" "$kind" "$tmp/$relay-pkg" "$tmp/leaf-pkg" >"$tmp/$kind-catalog.json"
done
for order in forward reverse; do
    stem="root-$order"
    if [ "$order" = forward ]; then
        init "$stem" relay-metrics relay-events
    else
        init "$stem" relay-events relay-metrics
    fi
    printf "file_format: definition/2\nimports:\n  metrics: ['lab.*']\n  events: ['lab.*']\n" >"$tmp/$stem/model.yaml"
    pkg "$stem"
    for file in manifest resolved; do
        "$cue" export "$tmp/$stem-pkg/$file.yaml" >"$tmp/$stem-$file.json"
    done
    python3 - "$tmp" "$stem" <<'PY'
from copy import deepcopy
import json
from pathlib import Path
import sys

tmp = Path(sys.argv[1])
stem = sys.argv[2]
read = lambda name: json.loads((tmp / f"{name}.json").read_text())
manifest = read(f"{stem}-manifest")
catalogs = {}
for name in ("metrics", "events"):
    catalog = read(f"{name}-catalog")
    catalogs[catalog["schema_url"]] = catalog
source = {
    "publication": {"schema_url": manifest["schema_url"], "stability": "stable"},
    "registry": {"mixed_relay_selectors": {
        "providers": [d["schema_url"] for d in manifest["dependencies"]],
        "metrics": ["lab.*"], "events": ["lab.*"],
    }},
    "dependencyInputs": {"mixedRelayCatalogs": catalogs},
}
def save(name, value):
    (tmp / f"{stem}-{name}.json").write_text(json.dumps(value))
save("authored", source)
for flaw in ("wrong-owner", "mismatched-definition", "leaf-is-relay"):
    bad = deepcopy(source)
    branches = bad["dependencyInputs"]["mixedRelayCatalogs"]
    event = branches["https://shared-mixed.example/relay-events/1.0.0"]
    attribute = event["rows"]["lab.event"]["payload"]["attributes"]["lab.code"]
    if flaw == "wrong-owner":
        attribute["provenance"]["source"] = event["schema_url"]
    elif flaw == "mismatched-definition":
        attribute["examples"] = [9007199254740992]
    else:
        bad_leaf = "https://shared-mixed.example/relay-metrics/1.0.0"
        for branch in branches.values():
            branch["direct"] = branch["wire_closure"] = [bad_leaf]
            for row in branch["rows"].values():
                row["owner"] = bad_leaf
                row["payload"]["attributes"]["lab.code"]["provenance"]["source"] = bad_leaf
    save(flaw, bad)
def both_attributes(model):
    for relay in model["dependencyInputs"]["mixedRelayCatalogs"].values():
        row, = relay["rows"].values()
        yield row["payload"]["attributes"]["lab.code"]

def with_tokens(name, model, tokens):
    text = json.dumps(model)
    for key, val in tokens.items():
        token = json.dumps(key)
        assert text.count(token) == 1, token
        text = text.replace(token, val)
    json.loads(text)
    (tmp / f"{stem}-{name}.json").write_text(text)

for name in ("example-kind", "note-presence", "enum-kind", "equivalent-floats", "equivalent-enum-floats"):
    model = deepcopy(source)
    first, second = both_attributes(model)
    if name == "note-presence":
        second["note"] = ""
        save(name, model)
    elif name == "example-kind":
        first["type"] = second["type"] = "any"
        second["examples"] = ["second-number"]
        with_tokens(name, model, {"second-number": "9007199254740993e0"})
    elif name in ("enum-kind", "equivalent-enum-floats"):
        for ident, attr in enumerate((first, second)):
            attr["type"] = {"members": [
                {"id": "sample", "value": f"enum-{ident}", "stability": "stable"}
            ]}
            attr.pop("examples")
        with_tokens(name, model, {"enum-0": "9007199254740993" if name == "enum-kind" else "9007199254740993.0",
                                 "enum-1": "9007199254740993e0" if name == "enum-kind" else "9007199254740993.00"})
    else:
        for ident, attr in enumerate((first, second)):
            attr["type"] = "any"
            attr["examples"] = [f"float-{ident}"]
        with_tokens(name, model, {"float-0": "9007199254740993.0", "float-1": "9007199254740993.00"})
PY
    printf 'package registry\n_metricGlobMatches: [["lab.counter"]]\n_eventGlobMatches: [["lab.event"]]\n' >"$tmp/$stem-rows.cue"
    "$cue" import -p registry "$tmp/$stem-authored.json" -o "$tmp/$stem-authored.cue"
    "$cue" vet -c "$module/registry.cue" "$module/package.cue" "$tmp/$stem-authored.cue" "$tmp/$stem-rows.cue"
    "$cue" export "$module/registry.cue" "$module/package.cue" "$tmp/$stem-authored.cue" "$tmp/$stem-rows.cue"         -e publicationArtifacts >"$tmp/$stem-native.json"
    if [ "${1:-}" != '--projection-only' ]; then
        "$cli" --quiet registry package --v2 --cue-file "$tmp/$stem-authored.cue" --skip-policies             --diagnostic-format json --diagnostic-stdout --resolved-registry-uri resolved.yaml             -o "$tmp/$stem-native-pkg" >"$tmp/$stem-native-diag.json" || { cat "$tmp/$stem-native-diag.json"; exit 1; }
        for file in manifest resolved; do
            "$cue" export "$tmp/$stem-native-pkg/$file.yaml" >"$tmp/$stem-native-$file.json"
        done
    fi
    # Use the actual selector matches: absent matches must not be the reason
    # a changed shared-leaf witness fails whole vet or expression export.
    for flaw in wrong-owner mismatched-definition leaf-is-relay example-kind note-presence enum-kind; do
        "$cue" import -p registry "$tmp/$stem-$flaw.json" -o "$tmp/$stem-$flaw.cue"
        if "$cue" vet -c "$module/registry.cue" "$module/package.cue" "$tmp/$stem-$flaw.cue" "$tmp/$stem-rows.cue" >"$tmp/refusal" 2>&1; then
            echo "CUE accepted $flaw" >&2
            exit 1
        fi
        if "$cue" export "$module/registry.cue" "$module/package.cue" "$tmp/$stem-$flaw.cue" "$tmp/$stem-rows.cue" \
            -e publicationArtifacts >"$tmp/bad-output" 2>"$tmp/refusal"; then
            echo "CUE projected $flaw" >&2
            exit 1
        fi
        test ! -s "$tmp/bad-output"
        if [ "${1:-}" != '--projection-only' ]; then
            if "$cli" --quiet registry package --v2 --cue-file "$tmp/$stem-$flaw.cue" --skip-policies                 --resolved-registry-uri resolved.yaml -o "$tmp/$stem-$flaw-pkg" >"$tmp/refusal" 2>&1; then
                echo "Native package accepted $flaw" >&2
                exit 1
            fi
            test ! -e "$tmp/$stem-$flaw-pkg"
        fi
    done
    for control in equivalent-floats equivalent-enum-floats; do
        "$cue" import -p registry "$tmp/$stem-$control.json" -o "$tmp/$stem-$control.cue"
        "$cue" vet -c "$module/registry.cue" "$module/package.cue" "$tmp/$stem-$control.cue" "$tmp/$stem-rows.cue"
        "$cue" export "$module/registry.cue" "$module/package.cue" "$tmp/$stem-$control.cue" "$tmp/$stem-rows.cue" \
            -e publicationArtifacts >"$tmp/$stem-$control-output.json"
        test -s "$tmp/$stem-$control-output.json"
    done
done
python3 - "$tmp" <<'PY'
import json
import sys
from pathlib import Path

tmp = Path(sys.argv[1])
def read(name): return json.loads((tmp / f"{name}.json").read_text())
def normalized(wire):
    catalog = wire.pop("attribute_catalog")
    assert len(catalog) == 1, catalog
    assert wire["registry"]["attributes"] == []
    for area in ("registry", "refinements"):
        for kind, name, requirement in (
            ("metrics", "lab.counter", "required"),
            ("events", "lab.event", {"opt_in": "A separate binding rationale."}),
        ):
            entry, = wire[area][kind]
            assert entry["name"] == name
            binding, = entry["attributes"]
            assert binding["base"] == 0 and binding["requirement_level"] == requirement
            row, = catalog
            assert row["key"] == "lab.code" and row["type"] == "int"
            assert type(row["examples"][0]) is int and row["examples"] == [9007199254740993]
            assert entry["provenance"] == row["provenance"]
            assert wire["dependencies"][row["provenance"]["source"]] == "https://shared-mixed.example/leaf/1.0.0"
            binding["base"] = row
    return wire
for order in ("forward", "reverse"):
    stem = f"root-{order}"
    stock = normalized(read(stem + "-resolved"))
    manifest = read(stem + "-manifest")
    assert len(manifest["dependencies"]) == 2 and len(stock["dependencies"]) == 3
    native = read(stem + "-native")
    assert native["manifest"] == manifest
    assert normalized(native["resolved"]) == stock
    if (tmp / f"{stem}-native-manifest.json").is_file():
        assert read(stem + "-native-manifest") == manifest
        assert normalized(read(stem + "-native-resolved")) == stock
PY
printf '%s\n' 'Opposite-kind relays share one exact leaf and attribute definition in both orders; binding requirement payloads remain distinct.'
