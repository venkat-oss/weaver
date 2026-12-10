#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
if [ "$#" -ne 6 ]; then
    printf 'Usage: %s ROOT_SCHEMA_URL short-first|long-first LEAF MIDDLE SHORT LONG\n' "$0" >&2
    exit 2
fi
root=$1 order=$2
shift 2
module=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
cue=${CUE:-cue}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
for role in leaf middle short long; do
    for part in manifest resolved; do
        "$cue" export "$1/$part.yaml" >"$tmp/$role-$part.json"
    done
    shift
done
python3 - "$tmp" "$root" "$order" <<'PY'
import json
from pathlib import Path
import sys

tmp, root, order = sys.argv[1:]
order = {"short-first": ["short", "long"], "long-first": ["long", "short"]}[order]
temp = Path(tmp)
def load(role, artifact):
    return json.loads((temp / f"{role}-{artifact}.json").read_text())
packages = {role: {"manifest": load(role, "manifest"), "wire": load(role, "resolved")}
            for role in ("leaf", "middle", "short", "long")}
source = {
    "publication": {"schema_url": root, "stability": "stable"},
    "registry": {"mixed_relay_selectors": {
        "providers": [packages[role]["manifest"]["schema_url"] for role in order],
        "metrics": ["*"],
        "events": [],
    }},
    "dependencyInputs": {"sharedLeafDiamond": packages},
}
(temp / "out.json").write_text(json.dumps(source))
PY
"$cue" import -p registry "$tmp/out.json" -o "$tmp/out.cue"
# Evaluate the actual canonical selector interface before exposing staged data.
"$cue" export "$module/registry.cue" "$tmp/out.cue" -e dependencySelectorInput >/dev/null
cat "$tmp/out.cue"
