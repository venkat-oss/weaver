#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
cd "$(dirname "$0")/.."
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/provider" "$tmp/markdown/nested"
cp cue-native/testdata/dependencies/provider.yaml "$tmp/provider/model.yaml"
cat >"$tmp/provider/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://provider.example/schemas/1.0.0
stability: stable
YAML
export NO_COLOR=1
"$stock" --quiet registry package -r "$tmp/provider" --v2 --skip-policies \
    --resolved-registry-uri resolved.yaml -o "$tmp/package"
cue-native/read-provider.sh "$tmp/package" demo.scope >"$tmp/provider.cue"
cat >"$tmp/registry.cue" <<'CUE'
package registry
registry: {
    attribute_dependency: "https://provider.example/schemas/1.0.0"
    attributes: "myapp.session.id": {
        type: "string"
        stability: "development"
        brief: "Session ID."
    }
    spans: "myapp.request": {
        kind: "client"
        stability: "development"
        brief: "Request."
        name: note: "Operation."
        attributes: {
            "myapp.session.id": requirement_level: "recommended"
            "demo.scope": requirement_level: "required"
        }
    }
}
CUE
cat >"$tmp/mapped.cue" <<'CUE'
package registry
markdownLinks: {
    registryRoot: "/guide"
    upstream: "https://provider.example/schemas/1.0.0": "https://upstream.example/docs/attributes/{namespace}.md"
}
CUE
sed 's@schemas/1.0.0@schemas/1.0.1@' "$tmp/mapped.cue" >"$tmp/unmapped.cue"
generate() {
    dest=$1
    shift
    "$native" --quiet registry generate cue-registry-markdown "$dest" --v2 --skip-policies \
        --cue-file "$tmp/registry.cue" --cue-file "$tmp/provider.cue" "$@"
}
generate "$tmp/generated" --cue-file "$tmp/mapped.cue"
generate "$tmp/unmapped" --cue-file "$tmp/unmapped.cue"
local='[`myapp.session.id`](/guide/attributes/myapp.md#myapp-session-id)'
remote='[`demo.scope`](https://upstream.example/docs/attributes/demo.md)'
grep -F "$local" "$tmp/generated/registry.md" >/dev/null
grep -F "$remote" "$tmp/generated/registry.md" >/dev/null
grep -F '<a id="myapp-session-id">`myapp.session.id`</a>' "$tmp/generated/attributes/myapp.md" >/dev/null
test ! -e "$tmp/generated/attributes/demo.md"
grep -Fx -- '- `demo.scope`' "$tmp/unmapped/registry.md" >/dev/null
if grep -F '[`demo.scope`](' "$tmp/unmapped/registry.md"; then
    echo "Unexpected link for unmapped provider version" >&2
    exit 1
fi

printf '[update-markdown]\nmarkdown_dir = "%s"\n' "$tmp/markdown" >"$tmp/config.toml"
cat >"$tmp/markdown/nested/request.md" <<'MD'
Introduction.

<!-- semconv registry.spans.myapp.request -->
Stale.
<!-- endsemconv -->

Handwritten tail.
MD
update() {
    "$native" --quiet --config "$tmp/config.toml" registry update-markdown \
        --target cue-registry-markdown --v2 --cue-file "$tmp/registry.cue" \
        --cue-file "$tmp/provider.cue" --cue-file "$tmp/mapped.cue" "$@"
}
cp "$tmp/markdown/nested/request.md" "$tmp/before.md"
if update --dry-run >"$tmp/stale.log" 2>&1; then
    echo 'Stale span reference passed dry-run' >&2
    exit 1
fi
grep -Fi 'differences in dry-run' "$tmp/stale.log" >/dev/null
cmp "$tmp/before.md" "$tmp/markdown/nested/request.md"
update
update --dry-run
sed -n '/^### `myapp.request` attributes$/,$p' "$tmp/generated/registry.md" >"$tmp/generated-fragment"
sed -n '/^<!-- semconv/{n; :body; /^<!-- endsemconv/d; p; n; b body;}' \
    "$tmp/markdown/nested/request.md" >"$tmp/embedded-fragment"
cmp "$tmp/generated-fragment" "$tmp/embedded-fragment"
grep -Fx 'Handwritten tail.' "$tmp/markdown/nested/request.md" >/dev/null
sed 's/{namespace}/{bogus}/' "$tmp/mapped.cue" >"$tmp/invalid.cue"
if generate "$tmp/invalid" --cue-file "$tmp/invalid.cue" >"$tmp/error.log" 2>&1; then
    echo "Unknown link placeholder passed validation" >&2
    exit 1
fi
test ! -e "$tmp/invalid"
printf '%s\n' "CUE span references: identical generated and embedded links, local anchors, exact provider version and unlinked fallback."
