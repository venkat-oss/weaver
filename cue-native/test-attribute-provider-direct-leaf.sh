#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
exec "$(dirname "$0")/test-attribute-provider-shared-leaf.sh" --direct-leaf
