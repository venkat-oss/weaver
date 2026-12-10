#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Optional native gRPC lane: curl must have HTTP/2 support.
set -eu
exec python3 "$(dirname "$0")/qualify-cue-otlp-span-grpc.py"
