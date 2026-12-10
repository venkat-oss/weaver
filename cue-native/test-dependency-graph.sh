#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
stock=${WEAVER:-weaver}
cue=${CUE:-cue}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
base=https://selection.example
url() {
    case "$1" in
        old) printf '%s/member/1.9.0\n' "$base" ;;
        new) printf '%s/member/1.10.0\n' "$base" ;;
        incompatible) printf '%s/member/2.0.0\n' "$base" ;;
        *) printf '%s/%s/1.0.0\n' "$base" "$1" ;;
    esac
}
printf '[resolve.schema_url_overrides]\n' >"$tmp/config.toml"
author() {
    registry_name=$1
    shift
    mkdir "$tmp/$registry_name"
    printf 'file_format: definition/2\n' >"$tmp/$registry_name/model.yaml"
    {
        printf 'file_format: definition_manifest/2.0\nschema_url: %s\nstability: stable\n' "$(url "$registry_name")"
        if [ "$#" -gt 0 ]; then
            printf 'dependencies:\n'
            for dep; do
                printf "  - schema_url: %s\n    registry_path: '%s'\n" "$(url "$dep")" "$tmp/$dep-pkg"
            done
        fi
    } >"$tmp/$registry_name/manifest.yaml"
    printf '"%s" = "%s"\n' "$(url "$registry_name")" "$tmp/$registry_name-pkg" >>"$tmp/config.toml"
}
package() {
    "$stock" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies \
        --diagnostic-format json --diagnostic-stdout --resolved-registry-uri resolved.yaml \
        -r "$tmp/$1" -o "$tmp/$1-pkg" >"$tmp/$1-diagnostics.json"
}
published() {
    package "$1" || { cat "$tmp/$1-diagnostics.json" >&2; return 1; }
    for artifact in manifest resolved; do
        "$cue" export "$tmp/$1-pkg/$artifact.yaml" >"$tmp/$1-$artifact.json"
    done
}

for member in old new incompatible; do
    author "$member"
    published "$member"
    author "via-$member" "$member"
    published "via-$member"
done
author relay via-old
published relay
author forward relay via-new
published forward
author reverse via-new relay
published reverse
author reject relay via-incompatible
if package reject; then
    printf 'The stock control unexpectedly accepted incompatible majors.\n' >&2
    exit 1
fi

python3 - "$tmp" <<'PY'
import copy
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
def read(name):
    return json.loads((root / f"{name}.json").read_text())
def write(name, value):
    (root / f"input-{name}.json").write_text(json.dumps({"dependencyGraphInput": value}))
def package(name):
    manifest = read(name + "-manifest")
    wire = read(name + "-resolved")
    assert wire["schema_url"] == manifest["schema_url"]
    return manifest["schema_url"], {
        "direct": [dep["schema_url"] for dep in manifest.get("dependencies", [])],
        "wire_closure": wire.get("dependencies", []),
    }
def seen(*names):
    return dict(package(name) for name in names)

old, new = (package(v)[0] for v in ("old", "new"))
via_old, via_new, relay = (package(v)[0] for v in ("via-old", "via-new", "relay"))
invented = "https://selection.example/observed-only/5.0.0"
for case in ("forward", "reverse"):
    url, inputs = package(case)
    # Manifest for via-old is evidence of the old edge. The old release's
    # package is deliberately unavailable, not an implicit leaf.
    evidence = {
        "root_schema_url": url,
        "direct": inputs["direct"],
        "packages": seen("relay", "via-old", "via-new", "new"),
    }
    # An observed edge is not automatically a claim of selected wire
    # closure. Deliberately retain an edge not present in that closure.
    if case == "forward":
        evidence["packages"][via_old]["direct"].append(invented)
    write(case, evidence)

zero_version = "https://selection.example/leaf/1.0.0"
url, _ = package("forward")
write("empty-root", {"root_schema_url": url, "direct": [], "packages": {}})
leaf = {"root_schema_url": url, "direct": [zero_version], "packages": {zero_version: {"wire_closure": []}}}
write("empty-closure", leaf)
unknown = copy.deepcopy(leaf)
del unknown["packages"][zero_version]["wire_closure"]
write("unknown", unknown)
write("unavailable", {**leaf, "packages": {}})
noncanonical = copy.deepcopy(leaf)
noncanonical["packages"][zero_version]["wire_closure"] = ["https://selection.example/invalid/01.0.0"]
write("noncanonical", noncanonical)
self_package = copy.deepcopy(leaf)
self_package["packages"][zero_version]["wire_closure"] = [url]
write("self", self_package)
cycle = {
    "root_schema_url": url,
    "direct": [relay],
    "packages": seen("relay", "via-old", "old"),
}
cycle["packages"][old]["direct"].append(relay)
write("cycle", cycle)
nodes = [f"https://selection.example/depth-{i}/1.0.0" for i in range(10)]
deep = {
    "root_schema_url": url,
    "direct": [nodes[0]],
    "packages": {a: {"direct": [b]} for a, b in zip(nodes, nodes[1:])},
}
deep["packages"][nodes[0]]["wire_closure"] = nodes[1:]
write("depth", deep)
major_graph = {
    "root_schema_url": url,
    "direct": [relay, package("via-incompatible")[0]],
    "packages": seen("relay", "via-incompatible"),
}
write("incompatible", major_graph)
diag, = read("reject-diagnostics")
err = diag["error"]["Resolver"]["IncompatibleDependencyVersions"]
assert {err["version1"], err["version2"]} == {"1.9.0", "2.0.0"}
PY

evaluate() {
    "$cue" import -p registry "$tmp/input-$1.json" -o "$tmp/input-$1.cue"
    "$cue" export cue-native/registry.cue cue-native/dependency-graph.cue "$tmp/input-$1.cue" -e dependencyGraph
}
for case in forward reverse empty-root empty-closure; do
    evaluate "$case" >"$tmp/actual-$case.json"
done
for case in unknown unavailable noncanonical self cycle depth incompatible; do
    if evaluate "$case" >"$tmp/invalid-output.json" 2>"$tmp/$case-errors.txt"; then
        printf 'CUE unexpectedly accepted invalid dependency evidence: %s\n' "$case" >&2
        exit 1
    fi
    test ! -s "$tmp/invalid-output.json"
done
grep -F 'incompatible dependency majors' "$tmp/incompatible-errors.txt" >/dev/null
grep -F 'circular dependency' "$tmp/cycle-errors.txt" >/dev/null
grep -F 'observed dependency path exceeds ten registry nodes' "$tmp/depth-errors.txt" >/dev/null
grep -F 'dependency closure includes root family' "$tmp/self-errors.txt" >/dev/null

python3 - "$tmp" <<'PY'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
def read(name):
    return json.loads((root / f"{name}.json").read_text())

for order in ("forward", "reverse"):
    actual = read("actual-" + order)
    source = read("input-" + order)["dependencyGraphInput"]
    manifest, resolved = (read(f"{order}-{artifact}") for artifact in ("manifest", "resolved"))
    url = manifest["schema_url"]
    assert actual["root_schema_url"] == url
    assert actual["direct"] == [row["schema_url"] for row in manifest["dependencies"]]
    assert actual["closure"] == resolved["dependencies"]
    assert actual["selected_by_family"]["https://selection.example/member"] == "https://selection.example/member/1.10.0"
    assert actual["observed"] == {url: source["direct"], **{key: pkg["direct"] for key, pkg in source["packages"].items()}}
    assert "https://selection.example/member/1.9.0" not in actual["closure"]
    assert "https://selection.example/member/1.9.0" not in actual["observed"]
    assert "https://selection.example/observed-only/5.0.0" not in actual["closure"]
    assert actual["observed"]["https://selection.example/member/1.10.0"] == []

empty = read("actual-empty-root")
assert empty["closure"] == [] and empty["selected_by_family"] == {}
assert empty["observed"] == {empty["root_schema_url"]: []}
leaf = read("actual-empty-closure")
assert leaf["closure"] == leaf["direct"] == ["https://selection.example/leaf/1.0.0"]
assert leaf["observed"] == {leaf["root_schema_url"]: leaf["direct"]}
PY
