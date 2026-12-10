#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
cue=${CUE:-cue}
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
packages=${WEAVER_PACKAGES:?A local pinned Weaver Packages checkout is required}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/current" "$tmp/rules"
git -C "$packages" show '40f160908195fe8042daeaddfdc6e7e2036aa986:policies/check/naming_conventions/attribute_name_collisions.rego' >"$tmp/rules/attribute_name_collisions.rego"
python3 - "$tmp/current/model.yaml" <<'PY'
import json
from pathlib import Path
import sys

dep = {"reason": "obsoleted", "note": "Obsolete."}
keys = {
    "demo.parent": {}, "demo.parent.child": {}, "demo.parent.child.deep": {},
    "demo.parent2": {}, "demo.parentish.child": {}, "demo.parent-child": {},
    "demo.retired": {"deprecated": dep}, "demo.retired.child": {},
    "demo.live": {}, "demo.live.retired": {"deprecated": dep},
    "demo.parent.child.retired": {"deprecated": dep},
}
attrs = [dict(key=k, brief="Name prefix test.", stability="stable", type="string", **v)
         for k, v in keys.items()]
Path(sys.argv[1]).write_text(json.dumps({"file_format": "definition/2", "attributes": attrs}))
PY
cat >"$tmp/policy.cue" <<'CUE'
package registry
packagePolicy: attribute_namespace_collisions: true
CUE
"$cue" export cue-native/registry.cue cue-native/import-v2.cue "$tmp/current/model.yaml" -l source: \
    -e registry >"$tmp/current.json"
"$cue" import -p registry -l registry: "$tmp/current.json" -o "$tmp/current.cue"
"$cue" export cue-native/registry.cue cue-native/materialized.cue cue-native/package-policy.cue \
    "$tmp/current.cue" "$tmp/policy.cue" -e packageFindings >"$tmp/cue.json"
require_deny() {
    status=0
    "$@" || status=$?
    test "$status" -eq 1
}
require_deny "$stock" --quiet registry check --v2 -r "$tmp/current" -p "$tmp/rules" \
    --diagnostic-format json --diagnostic-stdout >"$tmp/stock.json"
if [ "${WEAVER_ATTRIBUTE_NAMESPACE_PROJECTION_ONLY:-0}" != 1 ]; then
    require_deny "$native" --quiet registry check --v2 --cue-file "$tmp/current.cue" \
        --cue-policy-file "$tmp/policy.cue" --diagnostic-format json --diagnostic-stdout >"$tmp/native.json"
fi
python3 - "$tmp" <<'PY'
import json
from pathlib import Path
import sys

root = Path(sys.argv[1])

def read(name):
    return json.loads((root / name).read_bytes())

def findings(rows):
    return [
        {k: v for k, v in row["error"]["violation"].items()
         if k != "type" and not (k in ("signal_type", "signal_name") and v is None)}
        for row in rows if "violation" in row["error"]
    ]

def collision(name, child):
    return {
        "id": "naming_convention_attribute_namespace_collision",
        "level": "violation",
        "context": {"attribute_key": name, "colliding_attribute_key": child},
        "message": f"Attribute '{name}' name is used as a namespace in the following attribute '{child}'.",
    }

def sort(rows):
    return sorted(json.dumps(row, sort_keys=True) for row in rows)

expected = sort([
    collision("demo.parent", "demo.parent.child"),
    collision("demo.parent", "demo.parent.child.deep"),
    collision("demo.parent.child", "demo.parent.child.deep"),
])
assert sort(findings(read("stock.json"))) == expected
assert sort(read("cue.json")) == expected
if (root / "native.json").is_file():
    native = read("native.json")
    assert len(native) == 3 and sort(findings(native)) == expected
PY
printf '%s\n' "CUE attribute namespace policy matches pinned stock on nested prefixes and either-side deprecation."
