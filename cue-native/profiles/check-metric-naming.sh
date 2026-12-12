#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
if [ "$#" != 1 ] || [ ! -f "$1" ] || [ -L "$1" ]; then
    printf '%s\n' 'Usage: check-metric-naming.sh MODEL.cue (regular local file; no other options)' >&2
    exit 2
fi
case "$1" in
    -*) printf '%s\n' 'Pass a relative path starting with ./ or an absolute path.' >&2; exit 2 ;;
    *.cue) ;;
    *) printf '%s\n' 'The fixed profile requires a local CUE model.' >&2; exit 2 ;;
esac
profile=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)/metric-naming.cue
configuration=$(mktemp)
trap 'rm -f -- "$configuration"' EXIT
# Explicit empty config prevents inherited paths, finding filters and timeouts.
"${WEAVER_CLI:-weaver}" --quiet --config "$configuration" registry check --v2 \
    --cue-file "$1" --cue-policy-file "$profile" --diagnostic-format json
