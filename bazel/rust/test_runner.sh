#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
runfiles=$PWD
exe="$runfiles/$1"
manifest="$runfiles/$2"
directory=$3
weaver=$4
cue=$5
shift 5
semconv_v140=
if [[ ${1:-} == --semconv-v140 ]]; then
    semconv_v140="$runfiles/$2"
    shift 2
fi
patch_live_semconv_model=0
if [[ ${1:-} == --patch-live-semconv-model ]]; then
    patch_live_semconv_model=1
    shift
fi

# Weaver intentionally rejects symlinks in ordinary input. Materialize just
# the declared runfiles under an isolated, writable test fixture directory.
fixture_root=$(mktemp -d "$TEST_TMPDIR/weaver-fixtures.XXXXXXXX")
while IFS= read -r file; do
    [[ -n "$file" ]] || continue
    case "$file" in
        data/symbolic_test/semconv_registry/*) continue ;;
    esac
    dest="$fixture_root/$file"
    mkdir -p "$(dirname "$dest")"
    cp -L "$runfiles/$file" "$dest"
done < "$manifest"

unset WEAVER_BAZEL_SEMCONV_V140_ARCHIVE
if [[ -n "$semconv_v140" ]]; then
    archive="$fixture_root/bazel-fixtures/semconv-v1.40.tar.gz"
    mkdir -p "$(dirname "$archive")"
    cp -L "$semconv_v140" "$archive"
    export WEAVER_BAZEL_SEMCONV_V140_ARCHIVE="$archive"
fi
if [[ "$patch_live_semconv_model" == 1 ]]; then
    # Use the pinned bytes for the existing dependency, in the private fixture only.
    dependency_manifest="$fixture_root/crates/weaver_live_check/model/manifest.yaml"
    old='    registry_path: https://github.com/open-telemetry/semantic-conventions/archive/refs/tags/v1.40.0.zip[model]'
    [[ $(grep -Fxc -- "$old" "$dependency_manifest") == 1 ]]
    archive_yaml=${archive//\'/\'\'}
    while IFS= read -r line; do
        if [[ $line == "$old" ]]; then
            printf "    registry_path: '%s[model]'\n" "$archive_yaml"
        else
            printf '%s\n' "$line"
        fi
    done < "$dependency_manifest" > "$dependency_manifest.tmp"
    mv "$dependency_manifest.tmp" "$dependency_manifest"
fi

# This symlink is intentionally checked into the original test data.
if [[ -d "$fixture_root/crates/weaver_codegen_test/semconv_registry" ]]; then
    mkdir -p "$fixture_root/data/symbolic_test"
    ln -s ../../crates/weaver_codegen_test/semconv_registry "$fixture_root/data/symbolic_test/semconv_registry"
fi
if [[ "$weaver" != - ]]; then
    ln -s "$runfiles/$weaver" "$fixture_root/$weaver"
    export CARGO_BIN_EXE_weaver="$fixture_root/$weaver"
fi
if [[ "$cue" != - ]]; then
    export PATH="$(dirname "$runfiles/$cue"):$PATH"
    export CUE_REGISTRY=none
fi
mkdir -p "$fixture_root/$directory"
cd "$fixture_root/$directory"
export CARGO_MANIFEST_DIR=.
exec "$exe" "$@"
