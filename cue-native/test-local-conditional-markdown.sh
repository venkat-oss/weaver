#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
stock=$(realpath "$(command -v "${WEAVER:-weaver}")")
test "$("$stock" --version)" = "weaver 0.29.0"
if [ "${WEAVER_CONDITIONAL_ORACLE_ONLY:-0}" != 1 ]; then
    candidate=$(realpath "$(command -v "${WEAVER_CLI:-$root/target/debug/weaver}")")
fi
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
touch .weaver.toml
registry=$root/crates/weaver_codegen_test/semconv_registry
model=$root/cue-native/testdata/local-attributes/registry.cue
project=$root/cue-native/testdata/local-conditional-markdown
mkdir -p templates/registry/tgt
# Unchanged template, params, and jq expression from
# tests/registry_generate.rs::test_generate_template_when_gates_output.
cat >templates/registry/tgt/weaver.yaml <<'YAML'
params:
  gen_readme: false
templates:
  - template: "always.md"
    filter: "."
    application_mode: single
  - template: "readme.md"
    filter: "."
    application_mode: single
    when: "$params.gen_readme == true"
YAML
printf 'always\n' >templates/registry/tgt/always.md
printf 'readme\n' >templates/registry/tgt/readme.md

legacy() {
    "$stock" --quiet registry generate -r "$registry" -t templates --skip-policies "$@" tgt "$destination"
}
native() {
    "$candidate" --quiet registry generate --v2 --skip-policies --diagnostic-format json \
        --cue-file "$model" -t "$package" "$@" cue-local-conditional-markdown "$destination"
}
for case_name in default explicit-false enabled; do
    case "$case_name" in
        default) set -- ;;
        explicit-false) set -- -D gen_readme=false ;;
        enabled) set -- -D gen_readme=true ;;
    esac
    destination="$tmp/stock-$case_name" legacy "$@" 2>"$tmp/stock.log" || { cat "$tmp/stock.log" >&2; exit 1; }
    printf always | cmp - "$tmp/stock-$case_name/always.md"
    if [ "$case_name" = enabled ]; then
        printf readme | cmp - "$tmp/stock-$case_name/readme.md"
        test "$(find "$tmp/stock-$case_name" -type f | wc -l)" -eq 2
    else
        test "$(find "$tmp/stock-$case_name" -type f | wc -l)" -eq 1
    fi
    if [ "${WEAVER_CONDITIONAL_ORACLE_ONLY:-0}" != 1 ]; then
        destination="$tmp/native-$case_name" package="$project" native "$@"
        diff -r "$tmp/stock-$case_name" "$tmp/native-$case_name"
    fi
done
if [ "${WEAVER_CONDITIONAL_ORACLE_ONLY:-0}" = 1 ]; then
    printf 'Pinned stock conditional generator oracle passed.\n'
    exit 0
fi

package="$project"
destination="$tmp/absent/tree"
bad() {
    status=0
    native "$@" >"$tmp/failure" 2>&1 || status=$?
    test "$status" -eq 1 || { cat "$tmp/failure" >&2; return 1; }
    test ! -e "$tmp/absent"
}
bad -D 'gen_readme="true"'
bad -D gen_readme=true -D gen_readme=false
bad -D typo=true

# Omission or unauthorized output must fail before writing even always.md.
mkdir disabled-writes missing-readme stray
cat >disabled-writes/generator.cue <<'CUE'
package generator
generatorOutput: {always_md: "always", readme_md: "must not be written"}
CUE
cat >missing-readme/generator.cue <<'CUE'
package generator
generatorOutput: always_md: "always"
CUE
cat >stray/generator.cue <<'CUE'
package generator
generatorOutput: {always_md: "always", "../escape.md": "escape"}
CUE
package="$tmp/disabled-writes" bad
package="$tmp/missing-readme" bad -D gen_readme=true
package="$tmp/stray" bad
test ! -e "$tmp/escape.md"

# A caller-authored projection may use the canonical input but not change it.
mkdir artifact-from-registry
cat >artifact-from-registry/generator.cue <<'CUE'
package generator
import "strings"
generatorOutput: {
    always_md: strings.Join(generatorInput.attribute_names, ",")
    if generatorParameters.gen_readme {readme_md: "readme"}
}
CUE
destination="$tmp/from-registry" package="$tmp/artifact-from-registry" native
# A naming prefix alone does not determine code-generation visibility.
printf 'private.internal,public.alpha,public.beta' | cmp - "$tmp/from-registry/always.md"

mkdir existing
printf 'unchanged\n' >existing/always.md
destination="$tmp/existing" bad -D gen_readme=true
printf 'unchanged\n' | cmp - existing/always.md
test ! -e existing/readme.md
printf 'Conditional CUE Markdown: stock trees match; typed gating and no-clobber verified.\n'
