#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
expression=resolvedRegistry.metrics
if [ "${1:-}" = "--signals" ]; then
    expression=importedSignals
    shift
fi
if [ "$#" -ne 1 ]; then
    printf 'Usage: %s [--signals] REGISTRY.yaml\n' "$0" >&2
    exit 2
fi
module=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
cue=${CUE:-cue}
"$cue" vet -c "$module/registry.cue" "$module/import-v2.cue" "$1" -l source:
"$cue" export "$module/registry.cue" "$module/import-v2.cue" "$1" -l source: -e "$expression"
