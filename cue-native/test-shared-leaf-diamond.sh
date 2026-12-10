#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
module=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
stock=${WEAVER:-weaver}
cue=${CUE:-cue}
test "$("$stock" --version)" = "weaver 0.29.0"
bound=${WEAVER_DIAMOND_BOUND:-0}
badcases="missing-hop mixed-owner lying-payload wrong-closure wrong-edge wrong-refinement wrong-pin"
if [ "$bound" != 0 ]; then
 badcases="$badcases wrong-attribute-owner rival-attribute-payload wrong-attribute-level wrong-attribute-index wrong-attribute-visibility unused-attribute"
fi
if [ "$bound" = 2 ]; then
 badcases="$badcases second-wrong-owner conflicting-second-level duplicate-catalog-key reordered-catalog"
fi
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
url() { printf 'https://graphs.example/%s/1.0.0' "$1"; }
printf '[resolve.schema_url_overrides]\n' >"$tmp/config.toml"
init() {
 name=$1; shift; mkdir "$tmp/$name"
 printf '"%s" = "%s"\n' "$(url "$name")" "$tmp/$name-pkg" >>"$tmp/config.toml"
 {
  printf 'file_format: definition_manifest/2.0\nschema_url: %s\nstability: stable\n' "$(url "$name")"
  if [ "$#" -gt 0 ]; then
   printf 'dependencies:\n'
   for dep; do printf '  - schema_url: %s\n    registry_path: "%s"\n' "$(url "$dep")" "$tmp/$dep-pkg"; done
  fi
 } >"$tmp/$name/manifest.yaml"
}
package() { "$stock" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies --resolved-registry-uri resolved.yaml -r "$tmp/$1" -o "$tmp/$1-pkg" >"$tmp/$1.log" 2>&1 || { cat "$tmp/$1.log" >&2; return 1; }; }
init leaf
cat >"$tmp/leaf/model.yaml" <<'YAML'
file_format: definition/2
metrics:
  - name: lab.hits
    brief: Hits.
    stability: stable
    instrument: counter
    unit: "{call}"
YAML
if [ "$bound" != 0 ]; then
 cat >>"$tmp/leaf/model.yaml" <<'YAML'
    attributes:
      - ref: lab.tenant
        requirement_level: recommended
YAML
 if [ "$bound" = 2 ]; then
  cat >>"$tmp/leaf/model.yaml" <<'YAML'
      - ref: lab.attempt
        requirement_level: required
YAML
 fi
 cat >>"$tmp/leaf/model.yaml" <<'YAML'
attributes:
  - key: lab.tenant
    type: string
    brief: Tenant.
    stability: stable
YAML
 if [ "$bound" = 2 ]; then
  cat >>"$tmp/leaf/model.yaml" <<'YAML'
  - key: lab.attempt
    type: int
    brief: Attempt.
    stability: stable
YAML
 fi
fi
package leaf
for triple in middle:leaf short:leaf long:middle forward:short:long reverse:long:short; do
 oldifs=$IFS; IFS=:; set -- $triple; IFS=$oldifs
 name=$1; init "$@"
 cat >"$tmp/$name/model.yaml" <<'YAML'
file_format: definition/2
imports:
  metrics: [lab.hits]
YAML
 package "$name"
done
for role in leaf middle short long forward reverse; do
 for part in manifest resolved; do
  "$cue" export "$tmp/$role-pkg/$part.yaml" >"$tmp/$role-$part.json"
 done
done
python3 - "$tmp" "$bound" <<'PY'
import copy
import json
from pathlib import Path
import sys

temp = Path(sys.argv[1])
def get(role, part):
    return json.loads((temp / f"{role}-{part}.json").read_text())
def put(name, data):
    (temp / f"{name}-input.json").write_text(json.dumps(data))
def url(role):
    return f"https://graphs.example/{role}/1.0.0"

packages = {r: {"manifest": get(r, "manifest"), "wire": get(r, "resolved")}
            for r in ("leaf", "middle", "short", "long")}
for order in ("forward", "reverse"):
    put(order, {
        "diamondPackages": packages,
        "diamondRoot": url(order),
        "diamondOrder": ["short", "long"] if order == "forward" else ["long", "short"],
    })
def packages_case(name):
    broken = copy.deepcopy(packages)
    put(name, {"diamondPackages": broken, "diamondRoot": url("forward"),
               "diamondOrder": ["short", "long"]})
    return broken
broken = packages_case("missing-hop")
del broken["middle"]
put("missing-hop", {"diamondPackages": broken, "diamondRoot": url("forward"),
                    "diamondOrder": ["short", "long"]})
for name in ["mixed-owner", "lying-payload", "wrong-closure", "wrong-edge", "wrong-refinement", "wrong-pin"]:
    broken = copy.deepcopy(packages)
    long = broken["long"]
    if name == "mixed-owner":
        for container in ["registry", "refinements"]:
            long["wire"][container]["metrics"][0]["provenance"]["source"] = 1
    elif name == "lying-payload":
        for container in ["registry", "refinements"]:
            long["wire"][container]["metrics"][0]["brief"] = "Changed with same provenance."
    elif name == "wrong-closure":
        long["wire"]["dependencies"].reverse()
    elif name == "wrong-edge":
        long["manifest"]["dependencies"][0]["schema_url"] = url("leaf")
    elif name == "wrong-refinement":
        long["wire"]["refinements"]["metrics"][0]["id"] = "lab.different"
    else:
        long["wire"]["schema_url"] = url("short")
    put(name, {"diamondPackages": broken, "diamondRoot": url("forward"),
               "diamondOrder": ["short", "long"]})
if sys.argv[2] != "0":
    for name in ("wrong-attribute-owner", "rival-attribute-payload", "wrong-attribute-level",
                 "wrong-attribute-index", "wrong-attribute-visibility", "unused-attribute"):
        broken = copy.deepcopy(packages)
        long = broken["long"]["wire"]
        if name == "wrong-attribute-owner":
            long["attribute_catalog"][0]["provenance"]["source"] = 1
        elif name == "rival-attribute-payload":
            long["attribute_catalog"][0]["brief"] = "Rival declaration with the same key."
        elif name in ("wrong-attribute-level", "wrong-attribute-index"):
            field, value = ("requirement_level", "opt_in") if name.endswith("level") else ("base", 1)
            for container in ("registry", "refinements"):
                long[container]["metrics"][0]["attributes"][0][field] = value
        elif name == "wrong-attribute-visibility":
            long["registry"]["attributes"] = [0]
        else:
            for pkg in broken.values():
                for container in ("registry", "refinements"):
                    del pkg["wire"][container]["metrics"][0]["attributes"]
        put(name, {"diamondPackages": broken, "diamondRoot": url("forward"),
                   "diamondOrder": ["short", "long"]})
if sys.argv[2] == "2":
    for name in ("second-wrong-owner", "conflicting-second-level", "duplicate-catalog-key", "reordered-catalog"):
        broken = copy.deepcopy(packages)
        if name == "second-wrong-owner":
            broken["long"]["wire"]["attribute_catalog"][1]["provenance"]["source"] = 1
        elif name == "conflicting-second-level":
            for container in ("registry", "refinements"):
                broken["long"]["wire"][container]["metrics"][0]["attributes"][1]["requirement_level"] = "opt_in"
        else:
            # Coherently falsify all witnesses: pair equality alone cannot
            # detect aliases or a noncanonical wire index assignment.
            for pkg in broken.values():
                rows = pkg["wire"]["attribute_catalog"]
                if name == "duplicate-catalog-key":
                    rows[1]["key"] = rows[0]["key"]
                else:
                    rows.reverse()
        put(name, {"diamondPackages": broken, "diamondRoot": url("forward"),
                   "diamondOrder": ["short", "long"]})

PY
for name in forward reverse $badcases; do
 "$cue" import -p registry "$tmp/$name-input.json" -o "$tmp/$name-input.cue"
 if "$cue" export "$module/registry.cue" "$module/shared-leaf-diamond.cue" \
   "$tmp/$name-input.cue" -e diamondRead >"$tmp/$name-proof.json" 2>"$tmp/$name-proof.log"; then
  case "$name" in forward|reverse) ;; *) echo "diamond accepted $name" >&2; exit 1;; esac
 else
  case "$name" in forward|reverse) cat "$tmp/$name-proof.log" >&2; exit 1;; esac
  test ! -s "$tmp/$name-proof.json"
 fi
done
python3 - "$tmp" <<'PY'
import json
from pathlib import Path
import sys

temp = Path(sys.argv[1])
def get(role, part):
    return json.loads((temp / f"{role}-{part}.json").read_text())
def url(role):
    return f"https://graphs.example/{role}/1.0.0"
leaf, middle, short, long = map(url, ("leaf", "middle", "short", "long"))
for order, direct in [("forward", [short, long]), ("reverse", [long, short])]:
    root = url(order)
    proof = get(order, "proof")
    assert proof["manifest"] == get(order, "manifest")
    assert proof["resolved"] == get(order, "resolved")
    assert proof["graph"]["direct"] == direct
    assert proof["graph"]["observed"] == {
        root: direct, short: [leaf], long: [middle], middle: [leaf], leaf: [],
    }
    assert proof["graph"]["closure"] == sorted([leaf, middle, short, long])
    assert proof["symbol"] == {
        "symbol": {"kind": "metric", "namespace": "base", "id": "lab.hits"},
        "encounters": [{"via": via, "original_owner": leaf} for via in direct],
        "selected_owner": leaf,
    }
    assert proof["metric"] == get("leaf", "resolved")["registry"]["metrics"][0]
PY
printf '%s\n' 'Unequal-depth shared-leaf diamond: exact stock manifest/wire and owner-qualified evidence in both orders; malformed witnesses refused.'
for name in forward reverse; do
 case "$name" in forward) order=short-first;; reverse) order=long-first;; esac
 CUE="$cue" "$module/read-shared-leaf-diamond.sh" "$(url "$name")" "$order" \
  "$tmp/leaf-pkg" "$tmp/middle-pkg" "$tmp/short-pkg" "$tmp/long-pkg" >"$tmp/$name-staged.cue"
 printf 'package registry\n_metricGlobMatches: [["lab.hits"]]\n' >"$tmp/matches.cue"
 "$cue" vet -c "$module/registry.cue" "$module/package.cue" "$tmp/$name-staged.cue" "$tmp/matches.cue"
 "$cue" export "$module/registry.cue" "$module/package.cue" \
    "$tmp/$name-staged.cue" "$tmp/matches.cue" -e publicationArtifacts >"$tmp/$name-staged-wire.json"
 "$cue" export "$module/registry.cue" "$tmp/$name-staged.cue" "$tmp/matches.cue" \
   -e 'resolvedRegistry.dependency_symbols.metrics["lab.hits"]' >"$tmp/$name-staged-symbol.json"
 if [ "$bound" != 0 ]; then
   "$cue" export "$module/registry.cue" "$tmp/$name-staged.cue" "$tmp/matches.cue" -e 'resolvedRegistry.metrics["lab.hits"].attributes["lab.tenant"]' >"$tmp/$name-bound-attribute.json"
 fi
 if [ "$bound" = 2 ]; then
   "$cue" export "$module/registry.cue" "$tmp/$name-staged.cue" "$tmp/matches.cue" -e 'resolvedRegistry.metrics["lab.hits"].attributes["lab.attempt"]' >"$tmp/$name-second-attribute.json"
 fi
 if [ "${WEAVER_DIAMOND_NATIVE_TEST:-0}" = 1 ]; then
   cli=${WEAVER_CLI:-"$module/../target/debug/weaver"}
   "$cli" --quiet registry package --v2 --skip-policies --cue-file "$tmp/$name-staged.cue" \
      --resolved-registry-uri resolved.yaml -o "$tmp/$name-native"
   for part in manifest resolved; do
      "$cue" export "$tmp/$name-native/$part.yaml" >"$tmp/$name-actual-$part.json"
   done
 fi
done
python3 - "$tmp" <<'PY'
import json
from pathlib import Path
import sys
root = Path(sys.argv[1])
def read(name, role):
    return json.loads((root / f"{name}-{role}.json").read_text())
for name in ["forward", "reverse"]:
    staged = read(name, "staged-wire")
    assert read(name, "manifest") == staged["manifest"]
    assert read(name, "resolved") == staged["resolved"]
    assert read(name, "proof")["symbol"] == read(name, "staged-symbol")
    if (root / f"{name}-bound-attribute.json").exists():
        bound_attr = read(name, "bound-attribute")
        leaf_src = read("leaf", "manifest")["schema_url"]
        assert bound_attr == {
            "type": "string", "stability": "stable", "brief": "Tenant.",
            "requirement_level": "recommended", "provenance": {"source": leaf_src},
        }, bound_attr
        wire = staged["resolved"]
        assert wire["registry"]["attributes"] == []
        assert wire["dependencies"][wire["attribute_catalog"][0]["provenance"]["source"]] == leaf_src
    if (root / f"{name}-second-attribute.json").exists():
        assert read(name, "second-attribute") == {
            "type": "int", "stability": "stable", "brief": "Attempt.",
            "requirement_level": "required", "provenance": {"source": leaf_src},
        }
        assert [row["key"] for row in wire["attribute_catalog"]] == ["lab.attempt", "lab.tenant"]
        assert wire["registry"]["metrics"][0]["attributes"] == [
            {"base": 0, "requirement_level": "required"},
            {"base": 1, "requirement_level": "recommended"},
        ]
    for part in ["manifest", "resolved"]:
        if (root / f"{name}-actual-{part}.json").exists():
            assert read(name, f"actual-{part}") == staged[part]
PY
# An invalid staged witness must fail through the canonical publication
# path, not just through its standalone proof or package reader.
python3 - "$tmp" $badcases <<'PY'
import copy
import json
from pathlib import Path
import sys
root = Path(sys.argv[1])
forward = json.loads((root / "forward-input.json").read_text())
def canonical(raw):
    pkgs = raw["diamondPackages"]
    return {
        "publication": {"stability": "stable", "schema_url": raw["diamondRoot"]},
        "registry": {"mixed_relay_selectors": {
            "providers": [forward["diamondPackages"][role]["manifest"]["schema_url"]
                          for role in raw["diamondOrder"]],
            "metrics": ["*"],
            "events": [],
        }},
        "dependencyInputs": {"sharedLeafDiamond": pkgs},
    }
def put(name, data):
    (root / f"{name}-bad-staged.json").write_text(json.dumps(data))
for name in sys.argv[2:]:
    put(name, canonical(json.loads((root / f"{name}-input.json").read_text())))
invalid = canonical(copy.deepcopy(forward))
invalid["registry"]["mixed_relay_selectors"]["providers"][0] = forward["diamondRoot"]
put("wrong-selector-pin", invalid)
invalid = canonical(copy.deepcopy(forward))
invalid["registry"]["mixed_relay_selectors"]["events"] = ["*"]
put("wrong-selector-kind", invalid)
invalid = canonical(copy.deepcopy(forward))
del invalid["registry"]["mixed_relay_selectors"]
put("missing-selector", invalid)
if "wrong-attribute-owner" in sys.argv[2:]:
    invalid = canonical(copy.deepcopy(forward))
    invalid["registry"]["metrics"] = {"lab.hits": {
        "instrument": "counter", "unit": "{call}", "brief": "Local rival.",
        "stability": "stable",
    }}
    put("rival-metric", invalid)
PY
if [ "$bound" != 0 ]; then
 badcases="$badcases rival-metric"
fi
for name in $badcases wrong-selector-pin wrong-selector-kind missing-selector; do
 "$cue" import -p registry "$tmp/$name-bad-staged.json" -o "$tmp/$name-bad-staged.cue"
 if "$cue" export "$module/registry.cue" "$module/package.cue" \
      "$tmp/$name-bad-staged.cue" "$tmp/matches.cue" -e publicationArtifacts \
      >"$tmp/$name-bad-wire.json" 2>"$tmp/$name-bad-wire.log"; then
   printf 'Canonical publication accepted malformed graph: %s\n' "$name" >&2
   exit 1
 fi
 test ! -s "$tmp/$name-bad-wire.json"
 if [ "${WEAVER_DIAMOND_NATIVE_TEST:-0}" = 1 ]; then
   if "$cli" --quiet registry package --v2 --skip-policies --cue-file "$tmp/$name-bad-staged.cue" \
      --resolved-registry-uri resolved.yaml -o "$tmp/$name-refused" >"$tmp/$name-refused.log" 2>&1; then
      printf 'Native CLI published malformed graph: %s\n' "$name" >&2
      exit 1
   fi
   test ! -e "$tmp/$name-refused"
 fi
done
