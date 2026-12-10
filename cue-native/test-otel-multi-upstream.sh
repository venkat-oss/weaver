#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
exec cue-native/qualify-otel-multi-upstream.sh "${WEAVER_PACKAGES:?pinned packages checkout required}"
