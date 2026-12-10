#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
root=$(CDPATH="" cd -- "$(dirname -- "$0")" && pwd)
exec python3 "$root/locked-stock-graph.py" "$@"
