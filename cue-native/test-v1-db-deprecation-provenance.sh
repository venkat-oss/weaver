#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
module=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
cue=${CUE:-cue}
stock=${WEAVER:-weaver}
semconv=${WEAVER_SEMCONV_V140:?pinned OpenTelemetry semantic conventions checkout required}
revision=7fe537301d17919af7d7eb65b32e9be35da2c497
test "$(git -C "$semconv" rev-parse HEAD)" = "$revision"
test "$(git -C "$semconv" rev-parse 'HEAD^{tree}')" = 05a67b5cf42f44deeea293450ec12c0edc0d5706
test "$(sha256sum "$(command -v "$stock")" | cut -d' ' -f1)" = 480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
mkdir -p "$tmp/model"
for path in db/registry.yaml db/deprecated/registry-deprecated.yaml server/registry.yaml cassandra/registry.yaml azure/registry.yaml elasticsearch/registry.yaml; do
    mkdir -p "$tmp/model/$(dirname "$path")"
    git -C "$semconv" show "$revision:model/$path" >"$tmp/model/$path"
done
cat >"$tmp/model/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://db-deprecation.example/schemas/1.0.0
stability: development
YAML
cat >"$tmp/publication.cue" <<'CUE'
package registry
publication: {schema_url: "https://db-deprecation.example/schemas/1.0.0", stability: "development"}
CUE
touch "$tmp/config.toml"
set -- "$tmp/model/db/registry.yaml" "$tmp/model/db/deprecated/registry-deprecated.yaml" "$tmp/model/server/registry.yaml" "$tmp/model/cassandra/registry.yaml" "$tmp/model/azure/registry.yaml" "$tmp/model/elasticsearch/registry.yaml"
"$stock" --quiet --config "$tmp/config.toml" registry package -r "$tmp/model" --v2 --skip-policies \
    --diagnostic-format json --resolved-registry-uri resolved.yaml -o "$tmp/stock" >"$tmp/stock.out" 2>"$tmp/stock.err"
test ! -s "$tmp/stock.err"
"$module/import-mixed.sh" --with-sources "$@" >"$tmp/model.cue"
"$module/package.sh" "$tmp/native" "$tmp/model.cue" "$tmp/publication.cue"
for lane in stock native; do
    for artifact in resolved manifest; do
        "$cue" export "$tmp/$lane/$artifact.yaml" >"$tmp/$lane/$artifact.json"
    done
done
"$cue" export "$tmp/model.cue" -e mixedInputSources >"$tmp/sources.json"
"$cue" export "$tmp/model/db/deprecated/registry-deprecated.yaml" >"$tmp/raw.json"
python3 - "$tmp" <<'PY'
import json
from pathlib import Path
import sys
root = Path(sys.argv[1])
def read(path):
    return json.loads((root / path).read_text())
for artifact in ("resolved", "manifest"):
    assert read(f"native/{artifact}.json") == read(f"stock/{artifact}.json")
source, = [s for s in read("sources.json") if s["path"].endswith("db/deprecated/registry-deprecated.yaml")]
assert source["definition"] == read("raw.json")
authored = {x["id"]: x for x in source["definition"]["groups"][0]["attributes"]}
assert authored["db.redis.database_index"]["deprecated"] == {
    "reason": "uncategorized", "renamed_to": "Use `db.namespace` instead."
}
wire = {x["key"]: x for x in read("native/resolved.json")["attribute_catalog"]}
assert wire["db.redis.database_index"]["deprecated"] == {
    "reason": "uncategorized", "note": "Uncategorized."
}
def coldfusion(system):
    return next(m for m in system["type"]["members"] if m["id"] == "coldfusion")
assert coldfusion(authored["db.system"])["deprecated"] == {"reason": "obsoleted"}
assert coldfusion(wire["db.system"])["deprecated"] == {"reason": "obsoleted", "note": "Obsoleted."}
PY
cat >"$tmp/isolated.yaml" <<'YAML'
groups:
  - id: registry.lab
    type: attribute_group
    brief: Historical prose field.
    attributes:
      - id: lab.old
        type: int
        stability: development
        brief: Old field.
        deprecated:
          reason: uncategorized
          renamed_to: Old explanation.
YAML
if "$module/import-mixed.sh" "$tmp/isolated.yaml" >"$tmp/refused" 2>"$tmp/err"; then
    echo "Discarded an authored source-only deprecation field" >&2
    exit 1
fi
test ! -s "$tmp/refused"
grep -F 'V1 uncategorized attribute deprecation renamed_to is source-only' "$tmp/err" >/dev/null
sed 's/reason: uncategorized/reason: obsoleted/' "$tmp/isolated.yaml" >"$tmp/invalid.yaml"
if "$module/import-mixed.sh" --with-sources "$tmp/invalid.yaml" >"$tmp/refused" 2>"$tmp/err"; then
    echo "Accepted an out-of-scope structured deprecation" >&2
    exit 1
fi
test ! -s "$tmp/refused"
grep -F 'renamed_to: field not allowed' "$tmp/err" >/dev/null
echo 'V1 DB authored deprecation preserved; complete stock wire and manifest match.'
if [ -n "${WEAVER_CLI:-}" ]; then
    # Check only validates a complete authored snapshot; V1 directory package
    # cannot return its temporary retained source alongside stock wire.
    mv "$tmp/model/manifest.yaml" "$tmp/manifest.yaml"
    "$WEAVER_CLI" --quiet --config "$tmp/config.toml" registry check -r "$tmp/model" \
        --cue-v1-directory --cue-v1-recursive --skip-policies
    mv "$tmp/manifest.yaml" "$tmp/model/manifest.yaml"
    mkdir "$tmp/occupied"
    printf '%s\n' original >"$tmp/occupied/manifest.yaml"
    printf '%s\n' original >"$tmp/occupied/resolved.yaml"
    for destination in "$tmp/no-output" "$tmp/occupied"; do
        if "$WEAVER_CLI" --quiet --config "$tmp/config.toml" registry package -r "$tmp/model" \
            --v2 --cue-v1-directory --cue-v1-recursive --skip-policies --diagnostic-format json \
            --resolved-registry-uri resolved.yaml -o "$destination" >"$tmp/directory.out" 2>"$tmp/directory.err"; then
            echo 'Unexpected wire-only publication of source-only prose' >&2
            exit 1
        fi
        grep -F 'cannot publish source-only uncategorized attribute deprecation prose' "$tmp/directory.err" >/dev/null
    done
    test ! -e "$tmp/no-output"
    test "$(cat "$tmp/occupied/manifest.yaml")" = original
    test "$(cat "$tmp/occupied/resolved.yaml")" = original

    # A true rename is not historical prose: it passes the source-only guard,
    # but must still fail if its semantic target does not resolve.
    mkdir "$tmp/dangling"
    cp "$tmp/model/manifest.yaml" "$tmp/dangling/"
    sed -e 's/reason: uncategorized/reason: renamed/' \
        -e 's/renamed_to: Old explanation\./renamed_to: lab.missing/' \
        "$tmp/isolated.yaml" >"$tmp/dangling/registry.yaml"
    if "$WEAVER_CLI" --quiet --config "$tmp/config.toml" registry package -r "$tmp/dangling" \
        --v2 --cue-v1-directory --skip-policies --diagnostic-format json \
        --resolved-registry-uri resolved.yaml -o "$tmp/edge-output" >"$tmp/edge.out" 2>"$tmp/edge.err"; then
        echo 'Unexpected wire publication with an unresolved canonical rename' >&2
        exit 1
    fi
    grep -F 'no attribute lab.missing is defined' "$tmp/edge.err" >/dev/null
    test ! -e "$tmp/edge-output"
fi
