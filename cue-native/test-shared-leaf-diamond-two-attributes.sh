#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
WEAVER_DIAMOND_BOUND=2
export WEAVER_DIAMOND_BOUND
exec "$(dirname "$0")/test-shared-leaf-diamond.sh"
