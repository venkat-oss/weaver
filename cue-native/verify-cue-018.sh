#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."

cue=${CUE:-cue}
case "$("$cue" version | head -n 1)" in
    'cue version v0.18.0') ;;
    *) printf '%s\n' 'Run with the pinned CUE v0.18.0 executable.' >&2; exit 1 ;;
esac
if [ "$#" -ne 0 ]; then
    printf '%s\n' 'Usage: verify-cue-018.sh' >&2
    exit 2
fi

status=0
for spec in cue-native/*.cue cue-native/profiles/*.cue; do
    if ! grep -Fx '@version(v0.18.0)' "$spec" >/dev/null ||
        grep '^@version(' "$spec" | grep -Fvx '@version(v0.18.0)' >/dev/null; then
        printf 'Product CUE spec does not declare 0.18: %s\n' "$spec" >&2
        status=1
    fi
done
test "$status" -eq 0
"$cue" vet -c cue-native/registry.cue cue-native/testdata/http/*.cue
printf '%s\n' 'Product specs declare CUE 0.18; the canonical HTTP registry validates.'
