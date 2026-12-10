#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
if [ "${1:-}" = --direct-only ]; then
    exec cue-native/qualify-otel-attribute-pages.sh "${WEAVER_PACKAGES:?pinned packages checkout is required}"
fi
exec cue-native/qualify-otel-attribute-pages.sh --native "${WEAVER_PACKAGES:?pinned packages checkout is required}"
