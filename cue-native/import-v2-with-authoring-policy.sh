#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
if [ "$#" -ne 2 ]; then
    printf 'Usage: %s REGISTRY.yaml POLICY.cue\n' "$0" >&2
    exit 2
fi
module=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
cue=${CUE:-cue}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export CUE_REGISTRY=none CUE_CACHE_DIR="$tmp/cue-cache"

# The policy evaluation does not see authoring or resolution inputs.
# Re-ingest only its selected concrete data, not any other CUE fields.
cfg="$module/before-resolution-policy-config.cue"
"$cue" export "$cfg" "$2" -e 'beforeResolutionPolicy & #BeforeResolutionPolicy' >"$tmp/policy.json"
"$cue" import -p registry --list -l _beforeResolutionRawDocuments: "yaml:" "$1" -o "$tmp/authoring.cue"
set -- "$module/registry.cue" "$module/import-v2.cue" "$cfg" \
    "$module/before-resolution-rule.cue" "$module/before-resolution-policy.cue" "$tmp/authoring.cue" "$tmp/policy.json" \
    -l _beforeResolutionConfig:
# Force validation of every declaration even if the policy examines only
# metrics. Discard this typed view rather than feed defaults back to ingress.
"$cue" export "$@" -e '[_beforeResolutionDocuments, _beforeResolutionRawDocuments[0].file_format & "definition/2"]' >/dev/null
"$cue" export "$@" -e beforeResolutionReport >"$tmp/report.json"

if [ "$("$cue" export "$tmp/report.json" -e passed)" != true ]; then
    cat "$tmp/report.json" >&2
    exit 1
fi

# The same decoded snapshot is passed to the canonical importer, not the
# original mutable pathname; policy success does not waive its checks.
printf '%s\n' 'package registry' 'source: _beforeResolutionRawDocuments[0]' >"$tmp/source.cue"
"$cue" vet -c "$module/registry.cue" "$module/import-v2.cue" "$tmp/authoring.cue" "$tmp/source.cue"
"$cue" export "$module/registry.cue" "$module/import-v2.cue" "$tmp/authoring.cue" "$tmp/source.cue" -e importedSignals
