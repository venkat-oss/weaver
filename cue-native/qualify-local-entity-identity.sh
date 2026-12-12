#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")"
exec python3 ./qualify-local-entity-identity.py "$@"
