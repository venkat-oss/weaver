#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
cue=${CUE:-cue}
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
packages=${WEAVER_PACKAGES:?A local checkout of the pinned Weaver Packages oracle is required}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/current" "$tmp/rules"
for rule in metric_brief_format metrics_collisions; do
    git -C "$packages" show "40f160908195fe8042daeaddfdc6e7e2036aa986:policies/check/naming_conventions/$rule.rego" \
        >"$tmp/rules/$rule.rego"
done
python3 - "$tmp/current/model.yaml" <<'PY'
import json
from pathlib import Path
import sys

def metric(name, brief="Punctuated.", **extra):
    return dict(name=name, instrument="counter", stability="stable", unit="1", brief=brief, **extra)
exception = {"naming_conventions": {"policy_exceptions": ["metric_namespace_collision"]}}
unrelated = {"naming_conventions": {"policy_exceptions": ["unrelated_exception"]}}
deprecated = {"reason": "obsoleted", "note": "Use something else."}
metrics = [
    metric("app.active", "  Space then newline \n "),
    metric("app.active.children.deep", "Good. \n"),
    metric("app.active-ish"),
    metric("app.active2", " \n "),
    metric("app.annotated_parent", annotations=exception),
    metric("app.annotated_parent.child"),
    metric("app.annotated_child"),
    metric("app.annotated_child.child", annotations=exception),
    metric("app.unrelated_exception"),
    metric("app.unrelated_exception.child", annotations=unrelated),
    metric("app.deprecated_parent", deprecated=deprecated),
    metric("app.deprecated_parent.child"),
    metric("app.deprecated_child"),
    metric("app.deprecated_child.child", deprecated=deprecated),
    metric("app.tab", "\tEnds in tab.\t"),
]
Path(sys.argv[1]).write_text(json.dumps({"file_format": "definition/2", "metrics": metrics}))
PY
cat >"$tmp/policy.cue" <<'CUE'
package registry
packagePolicy: {
    metric_brief_period: true
    metric_namespace_collisions: true
}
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
    --diagnostic-format json --diagnostic-stdout=true >"$tmp/stock.json"
if [ "${WEAVER_METRIC_NAMING_PROJECTION_ONLY:-0}" != 1 ]; then
    require_deny "$native" --quiet registry check --v2 --cue-file "$tmp/current.cue" \
        --cue-policy-file "$tmp/policy.cue" --diagnostic-format json --diagnostic-stdout=true \
        >"$tmp/native.json"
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
        {k: v for k, v in row["error"]["violation"].items() if k != "type"}
        for row in rows if "violation" in row["error"]
    ]
def item(id, name, context, message):
    return {"id": id, "signal_type": "metric", "signal_name": name,
            "level": "violation", "context": context, "message": message}
def brief(name, text):
    return item("naming_convention_metric_brief_period", name, {"brief": text},
                f"Non-empty metric brief '{text}' must end with a period (.).")
def collision(name, child):
    return item("naming_convention_metric_namespace_collision", name, {"colliding_metric_name": child},
                f"Metric with name '{name}' is used as a namespace in the following metric '{child}'.")
def sort(rows):
    return sorted(map(lambda r: json.dumps(r, sort_keys=True), rows))

expected = sort([
    brief("app.active", "Space then newline"), brief("app.tab", "\tEnds in tab.\t"),
    collision("app.active", "app.active.children.deep"),
    collision("app.unrelated_exception", "app.unrelated_exception.child"),
])
stock = sort(findings(read("stock.json")))
assert stock == expected, stock
actual = sort(read("cue.json"))
assert actual == expected, actual
if (root / "native.json").is_file():
    native = sort(findings(read("native.json")))
    assert native == expected, native
PY
printf '%s\n' "CUE metric naming: exact trim, literal prefixes, deprecations and either-side exceptions match pinned stock."
