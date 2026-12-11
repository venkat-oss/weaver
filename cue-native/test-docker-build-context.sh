#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Pure filesystem check; no Docker daemon, build, or registry needed.
set -eu
cd "$(dirname "$0")/.."
root=$PWD
check=cue-native/check-docker-build-context.py
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

python3 "$check" --root "$root"
sed '/^COPY cue-native \/build\/cue-native$/d' Dockerfile >"$scratch/missing"
sed 's:^COPY cue-native /build/cue-native$:COPY cue-native /build/wrong-cue-native:' Dockerfile >"$scratch/wrong"
cp .dockerignore "$scratch/ignore"
printf '\n%s\n' 'cue-native/registry.cue' >>"$scratch/ignore"
for case in missing wrong; do
    if python3 "$check" --root "$root" --dockerfile "$scratch/$case" >"$scratch/log" 2>&1; then
        printf 'Expected the altered %s Docker context to refuse a missing source include\n' "$case" >&2
        exit 1
    fi
    grep -F 'cue-native/registry.cue not staged at /build/cue-native/registry.cue' "$scratch/log" >/dev/null
done
if python3 "$check" --root "$root" --ignore-file "$scratch/ignore" >"$scratch/log" 2>&1; then
    printf 'Expected an ignored checked-in source include to be refused\n' >&2
    exit 1
fi
grep -F 'cue-native/registry.cue not staged at /build/cue-native/registry.cue' "$scratch/log" >/dev/null
printf '%s\n' 'Docker context rejects missing, misdirected, and ignored literal Rust includes.'
