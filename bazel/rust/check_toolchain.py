#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Ensure Cargo and the Bazel first-party compiler/tool digest pins agree."""
from pathlib import Path
import re
import sys
import tomllib

cargo = tomllib.loads(Path(sys.argv[1]).read_text())["toolchain"]["channel"]
module = Path(sys.argv[2]).read_text()
bazel = re.search(r'^RUST_VERSION = "([^"]+)"$', module, re.M)
if not bazel or bazel[1] != cargo:
    raise SystemExit("rust-toolchain.toml and Bazel Rust versions differ")
pins = re.findall(r'^    "([^"]+\.tar\.xz)": "([a-f0-9]{64})",$', module, re.M)
if not pins or not all(cargo in name for name, _ in pins):
    raise SystemExit("Missing or stale Bazel Rust artifact digest")
