#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
stock=$(command -v "${WEAVER:-weaver}")
candidate=$(command -v "${WEAVER_CLI:-$root/target/debug/weaver}")
test "$("$stock" --version)" = "weaver 0.29.0"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
# Stock's generate-local -c can mean weaver.yaml; isolate by discovery.
touch .weaver.toml
legacy=$root/tests/registry_generate/jq_modules
fixtures=$root/cue-native/testdata/local-attributes
run_stock() {
    "$stock" --quiet registry generate -r "$legacy/model" -t "$legacy/templates" \
        --skip-policies "$@" jq_modules "$destination"
}
native() {
    "$candidate" --quiet registry generate --v2 --skip-policies --diagnostic-format json \
        --cue-file "$fixtures/registry.cue" -t "$package" \
        "$@" cue-local-attributes "$destination"
}
package=$fixtures/generator
for case_name in default enabled disabled; do
    case "$case_name" in
        default) set -- ;;
        enabled) set -- -D generate_public_attributes=true ;;
        disabled) set -- -D generate_public_attributes=false ;;
    esac
    destination="$tmp/stock-$case_name" run_stock "$@"
    destination="$tmp/native-$case_name" native "$@"
    if [ "$case_name" = disabled ]; then
        test ! -e "$tmp/stock-$case_name"
        test ! -e "$tmp/native-$case_name"
    else
        diff -r "$tmp/stock-$case_name" "$tmp/native-$case_name"
        printf 'public.alpha\npublic.beta' | cmp - "$tmp/native-$case_name/attributes.md"
    fi
done

# The caller's local package, rather than a hidden built-in prefix filter,
# selects and renders the fixed optional artifact.
mkdir custom
sed 's/public\./private./' "$package/generator.cue" >custom/generator.cue
destination="$tmp/custom-out" package="$tmp/custom" native
printf 'private.internal' | cmp - "$tmp/custom-out/attributes.md"

bad() {
    status=0
    native "$@" >"$tmp/failure" 2>&1 || status=$?
    test "$status" = 1
}
destination="$tmp/refused"
bad -D 'generate_public_attributes="false"'
test ! -e "$destination"
bad -D generate_public_attributes=false -D typo=true
test ! -e "$destination"
bad -D generate_public_attributes=false -D generate_public_attributes=false
test ! -e "$destination"
mkdir escape
cat >escape/generator.cue <<'CUE'
package generator
generatorOutput: "../escape.md": "must not be written"
CUE
package="$tmp/escape" bad -D generate_public_attributes=false
test ! -e "$destination"
test ! -e "$tmp/escape.md"
mkdir ignores-disable
cat >ignores-disable/generator.cue <<'CUE'
package generator
generatorOutput: attributes_md: "unexpected output"
CUE
package="$tmp/ignores-disable" bad -D generate_public_attributes=false
test ! -e "$destination"
mkdir rewrite
cat >rewrite/generator.cue <<'CUE'
package generator
generatorInput: attribute_names: ["public.injected"]
generatorOutput: attributes_md: "not a projection of the registry"
CUE
package="$tmp/rewrite" bad
test ! -e "$destination"
package="$tmp/missing" bad
test ! -e "$destination"

# Existing artifacts remain intact even when the package requests a write.
mkdir "$destination"
printf 'preserve me' >"$destination/attributes.md"
bad
printf 'preserve me' | cmp - "$destination/attributes.md"
# A false predicate leaves a preexisting destination alone on a successful run.
native -D generate_public_attributes=false
printf 'preserve me' | cmp - "$destination/attributes.md"

# Run these extra checks with the restricted candidate rather than inferring
# behavior from absent dependencies in Cargo's graph.
if [ "${WEAVER_GENERATOR_RESTRICTED:-0}" = 1 ]; then
    status=0
    "$candidate" --quiet registry generate --diagnostic-format json --skip-policies \
        -r "$tmp/absent-registry" -t "$tmp/absent-templates" jq_modules "$tmp/legacy-blocked" \
        >"$tmp/guard" 2>&1 || status=$?
    test "$status" = 1
    grep -F 'Jinja templates are unavailable in this build' "$tmp/guard"
    test ! -e "$tmp/legacy-blocked"
fi
