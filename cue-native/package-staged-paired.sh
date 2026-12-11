#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
module=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
exec "$module/_package-staged-diamond.sh" paired "$@"
