#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
exec python3 cue-native/testdata/mcp-oracle/verify.py "$PWD"
