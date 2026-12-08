#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
companion=metricProvider
mode=full
nodes="middle leaf"
case "${1:-}" in
    --peer) companion=metricPeer; shift ;;
    --catalog) companion=metricCatalogs; shift ;;
    --reexport) mode=reexport; nodes=middle; shift ;;
esac
case $mode:$companion in
    reexport:*|*:metricCatalogs) expected=2 ;;
    *) expected=3 ;;
esac
if [ "$#" -ne "$expected" ]; then
    printf 'Usage: %s [--peer] MIDDLE_PACKAGE_DIR LEAF_PACKAGE_DIR METRIC_NAME\n' "$0" >&2
    printf '       %s --catalog MIDDLE_PACKAGE_DIR LEAF_PACKAGE_DIR\n' "$0" >&2
    printf '       %s --reexport MIDDLE_PACKAGE_DIR METRIC_NAME\n' "$0" >&2
    exit 2
fi
module=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
cue=${CUE:-cue}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
for node in $nodes; do
    pkg=$(CDPATH='' cd -- "$1" && pwd)
    shift
    for part in Manifest Resolved; do
        case $part in Manifest) yaml=manifest ;; Resolved) yaml=resolved ;; esac
        test -f "$pkg/$yaml.yaml" || { printf 'Missing package artifact: %s.yaml\n' "$yaml" >&2; exit 1; }
        cp "$pkg/$yaml.yaml" "$tmp/$node$part.yaml"
        field=$node$part
        if [ "$field" = middleManifest ]; then field=middleManifestInput; fi
        "$cue" import -p registry -l "$field:" "$tmp/$node$part.yaml" -o "$tmp/$node$part.cue"
    done
done
evaluate() {
    "$cue" export "$module/registry.cue" "$module/read-metric-provider.cue" \
        "$tmp/"*.cue \
        -t "metric=$metric" -t "companion=$companion" -t "readmode=$mode" "$@"
}
metric=${1:-}
evaluate -e middleEdgeChecks >/dev/null
if [ "$mode" = full ]; then
    evaluate -e leafBindingChecks >/dev/null
    evaluate -e metricOriginChecks >/dev/null
else
    evaluate -e offlineScopeChecks >/dev/null
fi
evaluate -e entityBindingChecks >/dev/null
projection=$(evaluate -e metricProviderProjection --out cue)
printf 'package registry\n\n%s\n' "$projection"
