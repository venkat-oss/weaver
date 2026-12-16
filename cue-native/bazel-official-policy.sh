#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")"
exec python3 qualify-official-policy.py \
    --packages-archive "${WEAVER_PACKAGES_ARCHIVE:?}" \
    --stock "${WEAVER:?}" \
    --current-legacy "${WEAVER_CLI:?}" --native "${WEAVER_CLI:?}" \
    --cue "${CUE:?}" --require-enum-boundary-evidence --require-native \
    "${SCENARIO_OUTPUT_DIR:?}/official-policy"
