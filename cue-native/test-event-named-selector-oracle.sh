#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
stock=${WEAVER:-weaver}
cue_bin=${CUE:-cue}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
provider=https://example.test/event/1.0.0
consumer=https://example.test/consumer/1.0.0
mkdir "$tmp/provider" "$tmp/consumer"
cat >"$tmp/provider/manifest.yaml" <<YAML
file_format: definition_manifest/2.0
schema_url: $provider
stability: stable
YAML
cat >"$tmp/provider/model.yaml" <<'YAML'
file_format: definition/2
events:
  - name: lab.event
    stability: stable
    brief: Published base.
    requirement_level: opt_in
event_refinements:
  - id: lab.event.special
    ref: lab.event
    note: Named refinement.
YAML
cat >"$tmp/consumer/manifest.yaml" <<YAML
file_format: definition_manifest/2.0
schema_url: $consumer
stability: stable
dependencies:
  - schema_url: $provider
    registry_path: '$tmp/provider-pkg'
YAML
package() {
    "$stock" --quiet registry package --diagnostic-format json --diagnostic-stdout \
        --v2 --skip-policies --resolved-registry-uri resolved.yaml -r "$tmp/$1" -o "$tmp/$2" \
        >"$tmp/$2-diagnostics.json"
    "$cue_bin" export "$tmp/$2/resolved.yaml" >"$tmp/$2.json"
}
package provider provider-pkg

# Explicit references resolve against the combined event index.
cat >"$tmp/consumer/model.yaml" <<'YAML'
file_format: definition/2
event_refinements:
  - id: lab.downstream
    ref: lab.event.special
YAML
package consumer named
# Wildcard imports enumerate only base events, even though the named
# refinement was published and is accessible as a parent above.
cat >"$tmp/consumer/model.yaml" <<'YAML'
file_format: definition/2
imports:
  events: ['lab.event.s*']
YAML
package consumer wildcard-refinement
cat >"$tmp/consumer/model.yaml" <<'YAML'
file_format: definition/2
imports:
  events: ['lab.even?']
YAML
package consumer wildcard-base

python3 - "$tmp" "$provider" <<'PY'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])

def read(name):
    return json.loads((root / (name + ".json")).read_text())

def unmatched(name):
    return [item["error"]["UnmatchedImport"]
            for item in read(name + "-diagnostics")
            if "UnmatchedImport" in item["error"]]

def assert_base(row):
    assert row["name"] == "lab.event"
    assert row["brief"] == "Published base."
    assert row["requirement_level"] == "opt_in"
    assert "note" not in row

provider = read("provider-pkg")
base, = provider["registry"]["events"]
assert_base(base)
refs = {row["id"]: row for row in provider["refinements"]["events"]}
assert set(refs) == {"lab.event", "lab.event.special"}
assert_base(refs["lab.event"])
assert refs["lab.event.special"]["name"] == "lab.event"
assert refs["lab.event.special"]["note"] == "Named refinement."

named = read("named")
assert named["registry"]["events"] == []
child, = named["refinements"]["events"]
assert child == {**refs["lab.event.special"], "id": "lab.downstream"}
assert unmatched("named") == []

miss = read("wildcard-refinement")
assert miss["registry"]["events"] == []
assert miss["refinements"]["events"] == []
assert unmatched("wildcard-refinement") == [{"pattern": "lab.event.s*", "signal": "events"}]

hit = read("wildcard-base")
imported, = hit["registry"]["events"]
synthetic, = hit["refinements"]["events"]
assert_base(imported)
assert synthetic == {**imported, "id": "lab.event"}
assert hit["dependencies"][imported["provenance"]["source"]] == sys.argv[2]
assert unmatched("wildcard-base") == []
PY
