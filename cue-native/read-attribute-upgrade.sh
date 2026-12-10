#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
projection_key=attributeUpgrade
roles='original selected'
checks=attributeUpgradePackageChecks
output=attributeUpgradeProjection
count=2
case "${1:-}" in
    --for-group) projection_key=groupAttributeUpgrade; shift ;;
    --for-event-parent) projection_key=eventParentUpgrade; shift ;;
    --for-event-parent-selected)
        shift
        roles=selected
        checks=selectedAttributePackageChecks
        output=selectedEventParentUpgradeProjection
        count=1 ;;
esac
if [ "$#" -ne "$count" ]; then
    printf 'Usage: %s [--for-group|--for-event-parent] ORIGINAL_PACKAGE SELECTED_PACKAGE\n' "$0" >&2
    printf '       %s --for-event-parent-selected SELECTED_PACKAGE\n' "$0" >&2
    exit 2
fi
module=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
cue=${CUE:-cue}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
for role in $roles; do
    pkg=$(CDPATH='' cd -- "$1" && pwd)
    shift
    for part in manifest resolved; do
        test -f "$pkg/$part.yaml" || { printf 'Missing package artifact: %s.yaml\n' "$part" >&2; exit 1; }
        field="${role}_${part}"
        cp "$pkg/$part.yaml" "$tmp/$field.yaml"
        "$cue" import -p registry -l "$field:" "$tmp/$field.yaml" -o "$tmp/$field.cue"
    done
done
evaluate() {
    "$cue" export "$module/registry.cue" "$module/read-attribute-upgrade.cue" "$tmp/"*.cue "$@"
}
evaluate -e "$checks" >/dev/null
projection=$(evaluate -t "upgrade_key=$projection_key" -e "$output" --out cue)
printf 'package registry\n\n%s\n' "$projection"
