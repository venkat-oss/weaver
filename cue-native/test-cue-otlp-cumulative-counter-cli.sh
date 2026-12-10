#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
exec python3 "$(dirname "$0")/test-cue-otlp-gauge-cli.py" --cumulative-counter
