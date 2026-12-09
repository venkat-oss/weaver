#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
cd "$(dirname "$0")/.."
ref=${WEAVER:-weaver}
fork=${WEAVER_CLI:-target/debug/weaver}
fixture=cue-native/testdata/dependencies
provider_url=https://provider.example/schemas/1.0.0
consumer_url=https://root.example/schemas/1.0.0
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/provider" "$tmp/root" "$tmp/downstream"
printf '# No overrides.\n' >"$tmp/config.toml"
stock() { "$ref" --quiet --config "$tmp/config.toml" registry "$@"; }
native() { "$fork" --quiet --config "$tmp/config.toml" registry "$@"; }
cat >"$tmp/provider/manifest.yaml" <<YAML
file_format: definition_manifest/2.0
schema_url: $provider_url
stability: stable
YAML
cp "$fixture/provider.yaml" "$tmp/provider/model.yaml"
stock package --v2 --skip-policies -r "$tmp/provider" --resolved-registry-uri resolved.yaml -o "$tmp/provider-package"
cue-native/read-provider.sh "$tmp/provider-package" demo.scope >"$tmp/provider.cue"
if grep -F signal-specific "$tmp/provider.cue"; then
    printf '%s\n' 'Provider projection accidentally used the wrong catalog row.' >&2
    exit 1
fi
cp "$fixture/consumer.yaml" "$tmp/root/model.yaml"
cat >"$tmp/root/manifest.yaml" <<YAML
file_format: definition_manifest/2.0
schema_url: $consumer_url
stability: stable
dependencies:
  - schema_url: $provider_url
    registry_path: '$tmp/provider-package'
YAML
cat >"$tmp/publication.cue" <<CUE
package registry
publication: {schema_url: "$consumer_url", stability: "stable"}
CUE
cue_root="$fixture/registry.cue"
native check --v2 --skip-policies --cue-file "$cue_root" --cue-file "$tmp/provider.cue"
stock package --v2 --skip-policies -r "$tmp/root" --resolved-registry-uri resolved.yaml -o "$tmp/stock"
native package --v2 --skip-policies --cue-file "$cue_root" --cue-file "$tmp/provider.cue" \
    --cue-file "$tmp/publication.cue" --resolved-registry-uri resolved.yaml -o "$tmp/native"

for artifact in manifest resolved; do
    cue import -f -p registry -l actual: "$tmp/native/$artifact.yaml" -o "$tmp/actual.cue"
    cue import -f -p registry -l expected: "$tmp/stock/$artifact.yaml" -o "$tmp/expected.cue"
    cue export cue-native/testdata/package/cli-parity.cue "$tmp/actual.cue" "$tmp/expected.cue" -e parity >/dev/null
done
stock stats --v2 -r "$tmp/root" >"$tmp/stock.txt"
native stats --v2 --cue-file "$cue_root" --cue-file "$tmp/provider.cue" >"$tmp/native.txt"
cmp "$tmp/stock.txt" "$tmp/native.txt"
test "$(cue export cue-native/registry.cue cue-native/materialized.cue "$cue_root" "$tmp/provider.cue" \
    -e 'materialized.metrics[0].attributes[0].provenance.source' --out text)" = "$provider_url"
test "$(cue export cue-native/registry.cue "$cue_root" "$tmp/provider.cue" \
    -e 'resolvedRegistry.attributes.visible["demo.scope"].provenance.source' --out text)" = "$provider_url"

# Stock consumes the CUE output using a local provider override. Verify both
# the imported signal's owner and the referenced attribute's different owner.
cat >>"$tmp/config.toml" <<TOML
[resolve.schema_url_overrides]
"$provider_url" = "$tmp/provider-package"
TOML
cat >"$tmp/downstream/manifest.yaml" <<YAML
file_format: definition_manifest/2.0
schema_url: https://downstream.example/schemas/1.0.0
dependencies:
  - schema_url: $consumer_url
    registry_path: '$tmp/native'
YAML
cat >"$tmp/downstream/model.yaml" <<'YAML'
file_format: definition/2
imports:
  metrics:
    - root.hits
YAML
stock package --v2 --skip-policies -r "$tmp/downstream" --resolved-registry-uri resolved.yaml -o "$tmp/consumed"
cue import -p registry -l pkg: "$tmp/consumed/resolved.yaml" -o "$tmp/consumed.cue"
cat >"$tmp/assert.cue" <<CUE
package registry
pkg: _
let metric = pkg.registry.metrics[0]
let use = metric.attributes[0]
let attribute = pkg.attribute_catalog[use.base]
parity: true &
    (pkg.dependencies[metric.provenance.source] == "$consumer_url") &
    (pkg.dependencies[attribute.provenance.source] == "$provider_url") &
    (attribute.key == "demo.scope") &
    (attribute.note == "Used by root.") &
    (use.requirement_level == "required")
CUE
cue export "$tmp/assert.cue" "$tmp/consumed.cue" -e parity >/dev/null

reject_provider() {
    if cue-native/read-provider.sh "$1" "$2" >"$tmp/bad-provider.cue" 2>"$tmp/err"; then
        printf 'Provider reader accepted %s from %s\n' "$2" "$1" >&2
        exit 1
    fi
    test ! -s "$tmp/bad-provider.cue"
}
reject_provider "$tmp/provider-package" demo.private
reject_provider "$tmp/provider-package" demo.missing
reject_provider "$tmp/native" demo.scope
cp -R "$tmp/provider-package" "$tmp/wrong-schema"
sed -i 's|provider.example|different.example|' "$tmp/wrong-schema/resolved.yaml"
reject_provider "$tmp/wrong-schema" demo.scope
cp -R "$tmp/provider-package" "$tmp/bad-index"
sed -i '/^  - 0$/c\  - 400' "$tmp/bad-index/resolved.yaml"
reject_provider "$tmp/bad-index" demo.scope
cp -R "$tmp/provider-package" "$tmp/transitive-index"
printf '\ndependencies:\n- https://unloaded.example/schemas/1.0.0\n' >>"$tmp/transitive-index/resolved.yaml"
reject_provider "$tmp/transitive-index" demo.scope

reject_package() {
    if native package --v2 --skip-policies --cue-file "$cue_root" \
        --resolved-registry-uri resolved.yaml -o "$tmp/refused" "$@" >"$tmp/out" 2>"$tmp/err"; then
        printf 'Expected refusal for %s\n' "$*" >&2
        exit 1
    fi
    test ! -e "$tmp/refused"
}
reject_package --cue-file "$tmp/publication.cue"
sed 's|1.0.0|1.1.0|' "$tmp/provider.cue" >"$tmp/changed-version.cue"
reject_package --cue-file "$tmp/publication.cue" --cue-file "$tmp/changed-version.cue"
sed "s|$consumer_url|$provider_url|" "$tmp/publication.cue" >"$tmp/self.cue"
reject_package --cue-file "$tmp/self.cue" --cue-file "$tmp/provider.cue"
cat >"$tmp/local.cue" <<'CUE'
package registry
registry: attributes: "demo.scope": {
    type: "string"
    stability: "stable"
    brief: "A same-named local declaration."
    examples: "demo"
}
CUE
reject_package --cue-file "$tmp/publication.cue" --cue-file "$tmp/provider.cue" --cue-file "$tmp/local.cue"
printf '%s\n' 'CUE direct dependencies: decoded origins, use-site parity, downstream consumption, and ten refusals.'
