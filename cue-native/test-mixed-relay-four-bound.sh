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
url() { printf 'https://four.example/%s/1.0.0' "$1"; }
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
for name in metric-int metric-flag event-string event-double; do
    kind=${name%-*}s
    case "$name" in
        metric-int) type=int; example=9007199254740993; level=required ;;
        metric-flag) type=boolean; example=true; level=recommended ;;
        event-string) type=string; example='"distinct event value"'; level=opt_in ;;
        event-double) type=double; example=1.25; level=required ;;
    esac
    init "$name"
    {
        printf 'file_format: definition/2\nattributes:\n  - key: lab.code\n    type: %s\n    brief: %s code.\n    stability: stable\n    examples: [%s]\n' "$type" "$name" "$example"
        printf '%s:\n  - name: lab.%s\n    brief: %s signal.\n    stability: stable\n' "$kind" "$name" "$name"
        if [ "$kind" = metrics ]; then printf '    instrument: counter\n    unit: "{call}"\n'; fi
        printf '    attributes:\n      - ref: lab.code\n        requirement_level: %s\n' "$level"
    } >"$tmp/$name/model.yaml"
    pkg "$name"
    init "relay-$name" "$name"
    printf "file_format: definition/2\nimports:\n  %s: ['lab.*']\n" "$kind" >"$tmp/relay-$name/model.yaml"
    pkg "relay-$name"
    CUE="$cue" "$module/read-mixed-relay.sh" "$kind" "$tmp/relay-$name-pkg" "$tmp/$name-pkg" >"$tmp/$name-catalog.json"
done
for order in forward reverse; do
    stem="root-$order"
    if [ "$order" = forward ]; then
        init "$stem" relay-metric-int relay-event-string relay-metric-flag relay-event-double
    else
        init "$stem" relay-event-double relay-metric-flag relay-event-string relay-metric-int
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
for name in ("metric-int", "metric-flag", "event-string", "event-double"):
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
for flaw in ("wrong-owner", "missing-branch", "three-of-kind"):
    bad = deepcopy(source)
    branches = bad["dependencyInputs"]["mixedRelayCatalogs"]
    event = branches["https://four.example/relay-event-string/1.0.0"]
    if flaw == "wrong-owner":
        event["rows"]["lab.event-string"]["payload"]["attributes"]["lab.code"]["provenance"]["source"] = (
            "https://four.example/event-double/1.0.0")
    elif flaw == "missing-branch":
        del branches[event["schema_url"]]
    else:
        event["kind"] = "metrics"
        event["rows"]["lab.event-string"]["payload"].update(instrument="counter", unit="{call}")
    save(flaw, bad)
PY
    printf 'package registry\n_metricGlobMatches: [["lab.metric-flag", "lab.metric-int"]]\n_eventGlobMatches: [["lab.event-double", "lab.event-string"]]\n' >"$tmp/$stem-rows.cue"
    "$cue" import -p registry "$tmp/$stem-authored.json" -o "$tmp/$stem-authored.cue"
    "$cue" vet -c "$module/registry.cue" "$module/package.cue" "$tmp/$stem-authored.cue" "$tmp/$stem-rows.cue"
    "$cue" export "$module/registry.cue" "$module/package.cue" "$tmp/$stem-authored.cue" "$tmp/$stem-rows.cue"         -e publicationArtifacts >"$tmp/$stem-native.json"
    if [ "${1:-}" != '--projection-only' ]; then
        "$cli" --quiet registry package --v2 --cue-file "$tmp/$stem-authored.cue" --skip-policies             --diagnostic-format json --diagnostic-stdout --resolved-registry-uri resolved.yaml             -o "$tmp/$stem-native-pkg" >"$tmp/$stem-native-diag.json" || { cat "$tmp/$stem-native-diag.json"; exit 1; }
        for file in manifest resolved; do
            "$cue" export "$tmp/$stem-native-pkg/$file.yaml" >"$tmp/$stem-native-$file.json"
        done
    fi
    for flaw in wrong-owner missing-branch three-of-kind; do
        "$cue" import -p registry "$tmp/$stem-$flaw.json" -o "$tmp/$stem-$flaw.cue"
        if "$cue" vet -c "$module/registry.cue" "$tmp/$stem-$flaw.cue" >"$tmp/refusal" 2>&1; then
            echo "CUE accepted $flaw" >&2
            exit 1
        fi
        if [ "${1:-}" != '--projection-only' ]; then
            if "$cli" --quiet registry package --v2 --cue-file "$tmp/$stem-$flaw.cue" --skip-policies                 --resolved-registry-uri resolved.yaml -o "$tmp/$stem-$flaw-pkg" >"$tmp/refusal" 2>&1; then
                echo "Native package accepted $flaw" >&2
                exit 1
            fi
            test ! -e "$tmp/$stem-$flaw-pkg"
        fi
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
    assert len(catalog) == 4
    assert wire["registry"]["attributes"] == []
    expected = {
        "lab.metric-int": ("metric-int", "int", 9007199254740993, "required"),
        "lab.metric-flag": ("metric-flag", "boolean", True, "recommended"),
        "lab.event-string": ("event-string", "string", "distinct event value", "opt_in"),
        "lab.event-double": ("event-double", "double", 1.25, "required"),
    }
    used = set()
    for area in ("registry", "refinements"):
        for kind in ("metrics", "events"):
            values = wire[area][kind]
            assert len(values) == 2
            for entry in values:
                owner, tag, example, requirement = expected[entry["name"]]
                binding, = entry["attributes"]
                index = binding["base"]
                used.add(index)
                row = catalog[index]
                assert binding["requirement_level"] == requirement
                assert row["key"] == "lab.code" and row["type"] == tag
                observed, = row["examples"]
                assert type(observed) is type(example) and observed == example
                assert entry["provenance"] == row["provenance"]
                assert wire["dependencies"][row["provenance"]["source"]] == f"https://four.example/{owner}/1.0.0"
                binding["base"] = row
    assert used == {0, 1, 2, 3}
    return wire
for order in ("forward", "reverse"):
    stem = f"root-{order}"
    stock = normalized(read(stem + "-resolved"))
    manifest = read(stem + "-manifest")
    assert len(manifest["dependencies"]) == 4 and len(stock["dependencies"]) == 8
    native = read(stem + "-native")
    assert native["manifest"] == manifest
    assert normalized(native["resolved"]) == stock
    if (tmp / f"{stem}-native-manifest.json").is_file():
        assert read(stem + "-native-manifest") == manifest
        assert normalized(read(stem + "-native-resolved")) == stock
PY
printf '%s\n' 'Four disjoint relay branches preserve every selected owner and exact typed binding in both orders.'
