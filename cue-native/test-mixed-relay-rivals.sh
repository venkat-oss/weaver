#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
module=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
stock=${WEAVER:-weaver}
cli=${WEAVER_CLI:-"$module/../target/debug/weaver"}
cue=${CUE:-cue}
printf "[resolve.schema_url_overrides]\n" >"$tmp/config.toml"
case "${1:-}" in
  ''|--projection-only) ;;
  *) echo "usage: $0 [--projection-only]" >&2; exit 2 ;;
esac

url() { printf 'https://graphs.example/%s/1.0.0' "$1"; }
init() {
  name=$1
  shift
  mkdir "$tmp/$name"
  printf '"%s" = "%s"\n' "$(url "$name")" "$tmp/$name-pkg" >>"$tmp/config.toml"
  {
    printf 'file_format: definition_manifest/2.0\nschema_url: %s\nstability: stable\n' "$(url "$name")"
    if [ "$#" -gt 0 ]; then
      printf 'dependencies:\n'
      for dep; do
        printf '  - schema_url: %s\n    registry_path: "%s"\n' "$(url "$dep")" "$tmp/$dep-pkg"
      done
    fi
  } >"$tmp/$name/manifest.yaml"
}
pkg() {
  "$stock" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies \
    --diagnostic-format json --diagnostic-stdout --resolved-registry-uri resolved.yaml \
    -r "$tmp/$1" -o "$tmp/$1-pkg" >"$tmp/$1-diag.json"
}
render() {
  "$cue" export "$tmp/$1-pkg/resolved.yaml" >"$tmp/$1-resolved.json"
  "$cue" export "$tmp/$1-pkg/manifest.yaml" >"$tmp/$1-manifest.json"
}
for kind in metrics events; do
  for branch in one two; do
    leaf=$kind-$branch
    relay=relay-$leaf
    init "$leaf"
    {
      printf 'file_format: definition/2\n%s:\n' "$kind"
      for signal in shared "$branch"; do
        printf '  - name: lab.%s\n    brief: %s signal.\n    stability: stable\n' "$signal" "$kind"
        if [ "$kind" = metrics ]; then
          printf '    instrument: counter\n    unit: "{call}"\n'
        fi
      done
    } >"$tmp/$leaf/model.yaml"
    pkg "$leaf"
    init "$relay" "$leaf"
    printf "file_format: definition/2\nimports:\n  %s: ['lab.*']\n" "$kind" >"$tmp/$relay/model.yaml"
    pkg "$relay"
    CUE="$cue" "$module/read-mixed-relay.sh" "$kind" "$tmp/$relay-pkg" "$tmp/$leaf-pkg" >"$tmp/$relay-catalog.json"
  done
done

for kind in metrics events; do
  case "$kind" in
    metrics) other=events ;;
    events) other=metrics ;;
  esac
  for order in forward reverse; do
    first=relay-$kind-one
    second=relay-$kind-two
    if [ "$order" = reverse ]; then
      first=relay-$kind-two
      second=relay-$kind-one
    fi
    third=relay-$other-one
    for mode in unique collision; do
      root=$kind-$order-$mode
      init "$root" "$first" "$second" "$third"
      match=lab.two
      if [ "$mode" = collision ]; then match=lab.shared; fi
      printf "file_format: definition/2\nimports:\n  %s: ['%s', '%s', 'lab.absent*', 'lab.absent*']\n  %s: ['lab.shared']\n" \
        "$kind" "$match" "$match" "$other" >"$tmp/$root/model.yaml"
      if [ "$mode" = collision ]; then
        if pkg "$root"; then
          echo "Stock unexpectedly published same-kind rivals" >&2
          exit 1
        fi
        test ! -e "$tmp/$root-pkg/resolved.yaml"
        test ! -e "$tmp/$root-pkg/manifest.yaml"
      else
        pkg "$root"
        render "$root"
      fi
      python3 - "$tmp" "$root" "$kind" "$other" "$match" "$first" "$second" "$third" <<'PYINPUT'
import json
from pathlib import Path
import sys

tmp, name, kind, other, matched, *relays = sys.argv[1:]
root = Path(tmp)
def url(n):
    return f"https://graphs.example/{n}/1.0.0"
branch_urls = [url(r) for r in relays]
catalogs = {
    u: json.loads((root / f"{r}-catalog.json").read_text())
    for u, r in zip(branch_urls, relays)
}
source = {
    "publication": {"schema_url": url(name), "stability": "stable"},
    "registry": {"mixed_relay_selectors": {
        "providers": branch_urls, kind: [matched, matched, "lab.absent*", "lab.absent*"],
        other: ["lab.shared"],
    }},
    "dependencyInputs": {"mixedRelayCatalogs": catalogs},
}
(root / f"{name}.json").write_text(json.dumps(source))
matches = {kind: [[matched], [matched], [], []], other: [["lab.shared"]]}
(root / f"{name}-rows.cue").write_text("package registry\n" + "".join(
    f"_{sign[:-1]}GlobMatches: {json.dumps(rows)}\n" for sign, rows in matches.items()
))
PYINPUT
      "$cue" import -p registry "$tmp/$root.json" -o "$tmp/$root.cue"
      if [ "$mode" = collision ]; then
        if "$cue" export "$module/registry.cue" "$module/package.cue" \
            "$tmp/$root.cue" "$tmp/$root-rows.cue" -e publicationWire >"$tmp/$root-wire.json" 2>"$tmp/$root-refusal.log"; then
          echo "CUE unexpectedly published same-kind rivals" >&2
          exit 1
        fi
        test ! -s "$tmp/$root-wire.json"
        grep -F "duplicate mixed relay ${kind%s}.lab.shared" "$tmp/$root-refusal.log" >/dev/null
        grep -F "$(url "$kind-one")" "$tmp/$root-refusal.log" >/dev/null
        grep -F "$(url "$kind-two")" "$tmp/$root-refusal.log" >/dev/null
      else
        "$cue" vet -c "$module/registry.cue" "$module/package.cue" "$tmp/$root.cue" "$tmp/$root-rows.cue"
        "$cue" export "$module/registry.cue" "$module/package.cue" \
          "$tmp/$root.cue" "$tmp/$root-rows.cue" -e publicationArtifacts >"$tmp/$root-native.json"
        "$cue" export "$module/registry.cue" "$tmp/$root.cue" \
          -e dependencySelectorInput >"$tmp/$root-candidates.json"
        "$cue" export "$module/registry.cue" "$tmp/$root.cue" "$tmp/$root-rows.cue" \
          -e unmatchedDependencySelectors >"$tmp/$root-unmatched.json"
      fi
      if [ "${1:-}" != '--projection-only' ]; then
        if "$cli" --quiet registry package --v2 --cue-file "$tmp/$root.cue" \
            --skip-policies --resolved-registry-uri resolved.yaml --diagnostic-format json --diagnostic-stdout \
            -o "$tmp/$root-cli" >"$tmp/$root-cli-diag.json"; then
          test "$mode" = unique || { echo "CLI published same-kind rivals" >&2; exit 1; }
          "$cue" export "$tmp/$root-cli/resolved.yaml" >"$tmp/$root-cli-resolved.json"
          "$cue" export "$tmp/$root-cli/manifest.yaml" >"$tmp/$root-cli-manifest.json"
        else
          test "$mode" = collision || { cat "$tmp/$root-cli-diag.json"; exit 1; }
          test ! -e "$tmp/$root-cli"
          grep -F "duplicate mixed relay ${kind%s}.lab.shared" "$tmp/$root-cli-diag.json" >/dev/null
        fi
      fi
    done
  done
done
python3 - "$tmp" <<'PYCHECK'
from pathlib import Path
import json
import sys

tmp = Path(sys.argv[1])
def get(stem):
    return json.loads((tmp / f"{stem}.json").read_text())
def url(name):
    return f"https://graphs.example/{name}/1.0.0"
for kind, other, name_diagnostic, name_field in [
    ("metrics", "events", "DuplicateMetricName", "metric_name"),
    ("events", "metrics", "DuplicateGroupName", "group_name"),
]:
    for order in ["forward", "reverse"]:
        collision = f"{kind}-{order}-collision"
        rows, = [d["error"]["Resolver"]["CompoundError"] for d in get(f"{collision}-diag")]
        assert len(rows) == 2, rows
        group, = [d["DuplicateGroupId"] for d in rows if "DuplicateGroupId" in d]
        name, = [d[name_diagnostic] for d in rows if name_diagnostic in d]
        assert group["group_id"] == f"{kind[:-1]}.lab.shared"
        assert name[name_field] == "lab.shared"
        assert group["provenances"] == name["provenances"]
        assert {d["schema_url"] for d in group["provenances"]} == {url(kind+"-one"), url(kind+"-two")}
        stem = f"{kind}-{order}-unique"
        stock = get(f"{stem}-resolved")
        manifest = get(f"{stem}-manifest")
        actual = get(f"{stem}-native")
        assert actual["manifest"] == manifest
        assert actual["resolved"] == stock
        scoped, = stock["registry"][kind]
        assert scoped["name"] == "lab.two"
        assert stock["dependencies"][scoped["provenance"]["source"]] == url(kind+"-two")
        candidates = get(f"{stem}-candidates")
        assert candidates[kind]["names"] == ["lab.one", "lab.shared", "lab.two"]
        assert candidates[other]["names"] == ["lab.one", "lab.shared"]
        assert get(f"{stem}-unmatched") == {kind: ["lab.absent*", "lab.absent*"], other: []}
        expected = [{"signal": kind, "pattern": "lab.absent*"}] * 2
        def warnings(file):
            return [d["error"]["UnmatchedImport"] for d in get(file) if "UnmatchedImport" in d["error"]]
        assert warnings(f"{stem}-diag") == expected
        if (tmp / f"{stem}-cli-resolved.json").exists():
            assert get(f"{stem}-cli-manifest") == manifest
            assert get(f"{stem}-cli-resolved") == stock
            assert warnings(f"{stem}-cli-diag") == expected
PYCHECK
