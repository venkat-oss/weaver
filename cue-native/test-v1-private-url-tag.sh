#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Authoring-only tags must survive source import without inventing V2 semantics.
set -eu
cd "$(dirname "$0")/.."

fixture=${WEAVER_SEMCONV_V140:?pinned OpenTelemetry semantic-conventions v1.40.0 checkout required}
pin=7fe537301d17919af7d7eb65b32e9be35da2c497
cue=${CUE:-cue}
stock=${WEAVER:-weaver}
test "$("$stock" --version)" = 'weaver 0.29.0'
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
git -C "$fixture" archive "$pin" model/url/common.yaml model/url/registry.yaml >"$tmp/source.tar"
tar -xf "$tmp/source.tar" -C "$tmp"
(
    cd "$tmp/model/url"
    sha256sum -c <<'SHA'
705f5c485fb6d1565d6884879d069f4bcb6bfe3924d61f273bf013222ce39553  common.yaml
0292764b4b62359f61368ed1f82dd1e040129e0e4775566b37f54bf93a8fdeb9  registry.yaml
SHA
)
url="$tmp/model/url"
cat >"$url/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://lab.example/url/1.0.0
stability: development
YAML
cat >"$tmp/publication.cue" <<'CUE'
package registry
publication: {schema_url: "https://lab.example/url/1.0.0", stability: "development"}
CUE
touch "$tmp/config.toml"
package_stock() {
    "$stock" --quiet --config "$tmp/config.toml" registry package -r "$url" --v2 \
        --skip-policies --resolved-registry-uri resolved.yaml -o "$1"
}
package_native() {
    if [ -n "${WEAVER_CLI:-}" ]; then
        "$WEAVER_CLI" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies \
            --diagnostic-format json --cue-file "$tmp/native.cue" --cue-file "$tmp/publication.cue" \
            --resolved-registry-uri resolved.yaml -o "$1"
    else
        CUE="$cue" cue-native/package.sh "$1" "$tmp/native.cue" "$tmp/publication.cue"
    fi
}
package_stock "$tmp/stock"
CUE="$cue" cue-native/import-mixed.sh --with-sources "$url/common.yaml" "$url/registry.yaml" >"$tmp/native.cue"
package_native "$tmp/native"
sed '/tag: sensitive-information/d' "$url/common.yaml" >"$tmp/without-tags.yaml"
cp "$tmp/without-tags.yaml" "$url/common.yaml"
package_stock "$tmp/stock-without-tags"
cmp "$tmp/stock/resolved.yaml" "$tmp/stock-without-tags/resolved.yaml"
cmp "$tmp/stock/manifest.yaml" "$tmp/stock-without-tags/manifest.yaml"
tar -xf "$tmp/source.tar" -C "$tmp"

for name in manifest resolved; do
    for kind in stock native; do
        "$cue" export "$tmp/$kind/$name.yaml" >"$tmp/$kind-$name.json"
    done
done
"$cue" export "$tmp/native.cue" -e mixedInputSources >"$tmp/sources.json"
"$cue" export "$url/common.yaml" >"$tmp/common.json"
"$cue" export "$url/registry.yaml" >"$tmp/registry.json"
python3 - "$tmp" <<'PY'
import json
from pathlib import Path
import sys
root = Path(sys.argv[1])
def read(name):
    return json.loads((root / (name + ".json")).read_text())
assert read("stock-manifest") == read("native-manifest")
stock, native = read("stock-resolved"), read("native-resolved")
assert stock == native  # Complete decoded wire, not a selected subset.
assert not stock["registry"]["attribute_groups"]
assert len(stock["attribute_catalog"]) == 13
sources = {Path(item["path"]).name: item["definition"] for item in read("sources")}
assert sources == {"common.yaml": read("common"), "registry.yaml": read("registry")}
assert [attr["ref"] for attr in sources["common.yaml"]["groups"][0]["attributes"]
        if attr.get("tag") == "sensitive-information"] == ["url.full", "url.query"]
PY

refuse() {
    if CUE="$cue" cue-native/import-mixed.sh "$@" >"$tmp/refused.cue" 2>"$tmp/refused.err"; then
        echo "Unexpected acceptance of unsupported V1 private URL tag" >&2
        exit 1
    fi
    test ! -s "$tmp/refused.cue"
}
refuse "$url/common.yaml" "$url/registry.yaml"
grep -q 'private URL sensitivity tags require --with-sources' "$tmp/refused.err"
sed 's/tag: sensitive-information/tag: different/' "$url/common.yaml" >"$tmp/other-tag.yaml"
refuse --with-sources "$tmp/other-tag.yaml" "$url/registry.yaml"
cat >"$tmp/consumer.yaml" <<'YAML'
groups:
  - id: metric.lab.url
    type: metric
    metric_name: lab.url
    brief: A URL metric.
    stability: development
    instrument: counter
    unit: "{call}"
    extends: url
YAML
refuse --with-sources "$url/common.yaml" "$url/registry.yaml" "$tmp/consumer.yaml"
grep -q 'unused standalone helper in V1-only input' "$tmp/refused.err"
mkdir "$tmp/occupied"
printf '%s\n' original >"$tmp/occupied/manifest.yaml"
printf '%s\n' original >"$tmp/occupied/resolved.yaml"
if package_native "$tmp/occupied" >"$tmp/occupied.stdout" 2>"$tmp/occupied.stderr"; then
    echo "Unexpected replacement of an existing publication" >&2
    exit 1
fi
test "$(cat "$tmp/occupied/manifest.yaml")" = original
test "$(cat "$tmp/occupied/resolved.yaml")" = original

if [ -n "${WEAVER_CLI:-}" ]; then
    # Validation may observe source-only metadata; wire-only directory package
    # cannot use its ephemeral source sidecar to claim lossless publication.
    mkdir -p "$tmp/directory/url"
    cp "$url/common.yaml" "$url/registry.yaml" "$tmp/directory/url/"
    check_directory() {
        "$WEAVER_CLI" --quiet --config "$tmp/config.toml" registry check -r "$tmp/directory" \
            --cue-v1-directory --cue-v1-recursive --skip-policies --diagnostic-format json
    }
    publish_directory() {
        "$WEAVER_CLI" --quiet --config "$tmp/config.toml" registry package -r "$tmp/directory" \
            --v2 --cue-v1-directory --cue-v1-recursive --skip-policies --diagnostic-format json \
            --resolved-registry-uri resolved.yaml -o "$1"
    }
    check_directory
    # The file's placement must not hide a consuming definition at the typed barrier.
    for consumer in a-consumer.yaml z-consumer.yaml; do
        cp "$tmp/consumer.yaml" "$tmp/directory/url/$consumer"
        if check_directory >"$tmp/consumer.stdout" 2>"$tmp/consumer.stderr"; then
            echo 'Unexpected acceptance of a consumer of source-only tags' >&2
            exit 1
        fi
        grep -q 'unused standalone helper' "$tmp/consumer.stderr"
        rm "$tmp/directory/url/$consumer"
    done
    cp "$url/manifest.yaml" "$tmp/directory/"
    for out in "$tmp/directory-refused" "$tmp/occupied"; do
        if publish_directory "$out" >"$tmp/dir.stdout" 2>"$tmp/dir.stderr"; then
            echo 'Unexpected wire-only publication of source-only tags' >&2
            exit 1
        fi
        test ! -s "$tmp/dir.stdout"
        grep -q 'cannot publish source-only private URL sensitivity tags' "$tmp/dir.stderr"
    done
    test ! -e "$tmp/directory-refused"
    test "$(cat "$tmp/occupied/manifest.yaml")" = original
    test "$(cat "$tmp/occupied/resolved.yaml")" = original
    cp "$tmp/without-tags.yaml" "$tmp/directory/url/common.yaml"
    "$stock" --quiet --config "$tmp/config.toml" registry package -r "$tmp/directory" --v2 \
        --skip-policies --resolved-registry-uri resolved.yaml -o "$tmp/stock-directory-tagless"
    publish_directory "$tmp/directory-tagless"
    for artifact in manifest resolved; do
        "$cue" export "$tmp/stock-directory-tagless/$artifact.yaml" >"$tmp/stock-directory-tagless-$artifact.json"
        "$cue" export "$tmp/directory-tagless/$artifact.yaml" >"$tmp/directory-tagless-$artifact.json"
    done
    # JSON object key order differs between stock and CUE serializers.
    # Compare every decoded field and every ordered array unchanged.
    python3 - "$tmp" <<'PYPARITY'
import json
from pathlib import Path
import sys
root = Path(sys.argv[1])
for artifact in ("manifest", "resolved"):
    oracle = json.loads((root / f"stock-directory-tagless-{artifact}.json").read_bytes())
    native = json.loads((root / f"directory-tagless-{artifact}.json").read_bytes())
    assert oracle == native, artifact
PYPARITY
fi
