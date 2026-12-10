#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
stock=${WEAVER:-weaver}
cue=${CUE:-cue}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Two root branches, each re-exporting a same-named metric. The old
# branch adds a second bridge so the graph isn't limited to direct
# competitors or to a perfectly balanced diamond.
url() {
    case "$1" in
        old) printf '%s\n' https://graph.example/member/1.9.0 ;;
        new) printf '%s\n' https://graph.example/member/1.10.0 ;;
        major) printf '%s\n' https://graph.example/member/2.0.0 ;;
        *) printf 'https://graph.example/%s/1.0.0\n' "$1" ;;
    esac
}
printf '[resolve.schema_url_overrides]\n' >"$tmp/config.toml"
manifest() {
    directory=$1
    shift
    mkdir "$tmp/$directory"
    printf 'file_format: definition_manifest/2.0\nschema_url: %s\nstability: stable\n' "$(url "$directory")" >"$tmp/$directory/manifest.yaml"
    if [ "$#" -gt 0 ]; then
        printf 'dependencies:\n' >>"$tmp/$directory/manifest.yaml"
        for dep; do
            printf "  - schema_url: %s\n    registry_path: '%s'\n" "$(url "$dep")" "$tmp/$dep-pkg" >>"$tmp/$directory/manifest.yaml"
        done
    fi
    printf '"%s" = "%s"\n' "$(url "$directory")" "$tmp/$directory-pkg" >>"$tmp/config.toml"
}
package() {
    "$stock" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies \
        --diagnostic-format json --diagnostic-stdout --resolved-registry-uri resolved.yaml \
        -r "$tmp/$1" -o "$tmp/$1-pkg" >"$tmp/$1-diag.json"
}
package_success() {
    package "$1" || { cat "$tmp/$1-diag.json" >&2; return 1; }
    for artifact in manifest resolved; do
        "$cue" export "$tmp/$1-pkg/$artifact.yaml" >"$tmp/$1-$artifact.json"
    done
}
package_failure() {
    if package "$1"; then
        printf 'Stock unexpectedly packaged invalid graph: %s\n' "$1" >&2
        exit 1
    fi
    test ! -e "$tmp/$1-pkg/manifest.yaml"
    test ! -e "$tmp/$1-pkg/resolved.yaml"
}
cat >"$tmp/import.yaml" <<'YAML'
file_format: definition/2
imports:
  metrics: ['lab.over*']
YAML
cat >"$tmp/exact.yaml" <<'YAML'
file_format: definition/2
metric_refinements:
  - id: lab.child
    ref: lab.overlap
YAML
printf 'file_format: definition/2\n' >"$tmp/none.yaml"

for leaf in old new major rival; do
    manifest "$leaf"
    cat >"$tmp/$leaf/model.yaml" <<YAML
file_format: definition/2
metrics:
  - name: lab.overlap
    instrument: counter
    unit: "1"
    brief: Value from $leaf.
    stability: stable
YAML
    package_success "$leaf"
    manifest "via-$leaf" "$leaf"
    cp "$tmp/import.yaml" "$tmp/via-$leaf/model.yaml"
    package_success "via-$leaf"
done
manifest relay-old via-old
cp "$tmp/import.yaml" "$tmp/relay-old/model.yaml"
package_success relay-old

for competitor in new major rival; do
    for mode in none exact import; do
        for order in forward reverse; do
            root="$competitor-$mode-$order"
            case "$order" in
                forward) manifest "$root" relay-old "via-$competitor" ;;
                reverse) manifest "$root" "via-$competitor" relay-old ;;
            esac
            cp "$tmp/$mode.yaml" "$tmp/$root/model.yaml"
            case "$competitor:$mode" in
                new:*|rival:none) package_success "$root" ;;
                *) package_failure "$root" ;;
            esac
        done
    done
done

python3 - "$tmp" <<'PY'
import json
import sys
from pathlib import Path

tmp = Path(sys.argv[1])
def load(name):
    return json.loads((tmp / f"{name}.json").read_text())
def url(registry, version="1.0.0"):
    return f"https://graph.example/{registry}/{version}"
def resolver_error(case):
    diagnostic, = load(case + "-diag")
    return diagnostic["error"]["Resolver"]

old, new, rival = url("member", "1.9.0"), url("member", "1.10.0"), url("rival")
relay = load("relay-old-resolved")
old_metric, = relay["registry"]["metrics"]
assert relay["dependencies"][old_metric["provenance"]["source"]] == old
assert old_metric["brief"] == "Value from old."

for order in ("forward", "reverse"):
    for mode in ("none", "exact", "import"):
        case = f"new-{mode}-{order}"
        direct = [url("relay-old"), url("via-new")]
        if order == "reverse":
            direct.reverse()
        assert load(case + "-manifest")["dependencies"] == [{"schema_url": d} for d in direct]
        resolved = load(case + "-resolved")
        assert resolved["dependencies"] == sorted([*direct, url("via-old"), new])
        assert old not in resolved["dependencies"]

        registry = resolved["registry"]["metrics"]
        refinements = resolved["refinements"]["metrics"]
        if mode == "none":
            assert registry == refinements == []
        elif mode == "exact":
            assert registry == []
            child, = refinements
            assert (child["id"], child["name"], child["brief"]) == (
                "lab.child", "lab.overlap", "Value from new."
            )
            # The downstream refinement is a local definition, not an
            # imported metric. Inheritance doesn't assign foreign identity.
            assert "provenance" not in child
        else:
            metric, = registry
            base, = refinements
            assert base == {**metric, "id": "lab.overlap"}
            assert metric["name"] == "lab.overlap"
            assert metric["brief"] == "Value from new."
            assert resolved["dependencies"][metric["provenance"]["source"]] == new

        # Incompatibility is a graph error, even with no references at all.
        error = resolver_error(f"major-{mode}-{order}")["IncompatibleDependencyVersions"]
        assert error["name"] == "graph.example/member"
        assert {error["version1"], error["version2"]} == {"1.9.0", "2.0.0"}

    # Distinct families may coexist if not used. Once referenced, exact
    # lookup reports origin ambiguity while a wildcard reports duplicate names.
    unrelated = load(f"rival-none-{order}-resolved")
    assert unrelated["dependencies"] == sorted([old, rival, url("via-old"), url("relay-old"), url("via-rival")])
    assert unrelated["registry"]["metrics"] == unrelated["refinements"]["metrics"] == []
    exact = resolver_error(f"rival-exact-{order}")["AmbiguousReference"]
    assert exact["ref"] == "lab.overlap"
    assert {exact["schema_url1"], exact["schema_url2"]} == {old, rival}

    errors = resolver_error(f"rival-import-{order}")["CompoundError"]
    assert len(errors) == 2
    by_kind = {kind: details for error in errors for kind, details in error.items()}
    assert set(by_kind) == {"DuplicateGroupId", "DuplicateMetricName"}
    assert by_kind["DuplicateGroupId"]["group_id"] == "metric.lab.overlap"
    assert by_kind["DuplicateMetricName"]["metric_name"] == "lab.overlap"
    for details in by_kind.values():
        assert {p["schema_url"] for p in details["provenances"]} == {old, rival}
PY
