#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
if ! curl --version | grep -q '^Features:.* HTTP2 '; then
    printf '%s\n' 'A curl build with HTTP/2 support is required for OTLP/gRPC qualification.' >&2
    exit 1
fi
exec python3 cue-native/test-otlp-http-cli.py --grpc
