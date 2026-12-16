# SPDX-License-Identifier: Apache-2.0
"""Check the two Bazel-rendered installers against exact published bytes."""
import hashlib
from pathlib import Path
import sys

from python.runfiles import runfiles

EXPECTED = (
    "0aea6e04aa0c4c8cb7130d74f57fb49e95b7e0dfa5cef9aabf79ddbf853f3452",
    "b61bd3553e6d16eaacab36331ae9a2ed885330d6c5a85eed16bb7997e549df85",
)

if __name__ == "__main__":
    resolver = runfiles.Create()
    for name, expected in zip(sys.argv[1:], EXPECTED, strict=True):
        script = Path(resolver.Rlocation(name))
        if hashlib.sha256(script.read_bytes()).hexdigest() != expected:
            raise SystemExit(f"installer differs from the published oracle: {script.name}")
