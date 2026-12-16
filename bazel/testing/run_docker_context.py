#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Run the original Docker context contract over an explicitly supplied Git index."""
from hashlib import sha256
import os
from pathlib import Path
import subprocess
import sys
import tempfile

from python.runfiles import runfiles

FILES = ("cue-native/test-docker-build-context.sh",
         "cue-native/check-docker-build-context.py", "Dockerfile", ".dockerignore")


def main():
    value = os.environ.get("WEAVER_SOURCE_ROOT", "")
    if not Path(value).is_absolute():
        raise SystemExit("Set WEAVER_SOURCE_ROOT to the absolute path of an indexed Weaver checkout.")
    source = Path(value).resolve(strict=True)
    resolver = runfiles.Create()
    if len(sys.argv[1:]) != len(FILES) or resolver is None:
        raise SystemExit("Launch this source-context test through Bazel.")
    inputs = tuple(Path(resolver.Rlocation(key)) for key in sys.argv[1:])
    with tempfile.TemporaryDirectory(dir=Path(os.environ["TEST_TMPDIR"]).resolve(strict=True)) as tmp:
        env = {
            "PATH": "/usr/bin:/bin",
            "HOME": tmp,
            "TMPDIR": tmp,
            "LC_ALL": "C",
            "GIT_ALLOW_PROTOCOL": "file",
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_CONFIG_COUNT": "1",
            "GIT_CONFIG_KEY_0": "core.fsmonitor",
            "GIT_CONFIG_VALUE_0": "false",
            "GIT_OPTIONAL_LOCKS": "0",
        }
        git = ["git", "-C", source]
        top = subprocess.check_output([*git, "rev-parse", "--show-toplevel"], env=env, text=True)
        if Path(top.strip()).resolve() != source:
            raise SystemExit("WEAVER_SOURCE_ROOT must be the root of the Weaver checkout.")

        def snapshot():
            for bound, relative in zip(inputs, FILES, strict=True):
                if bound.read_bytes() != (source / relative).read_bytes():
                    raise SystemExit(f"Checkout does not match Bazel input: {relative}")
            subprocess.run([*git, "diff", "--quiet", "--no-ext-diff"], env=env, check=True)
            if subprocess.check_output([*git, "ls-files", "--others", "--exclude-standard", "-z"], env=env):
                raise SystemExit("Index the complete source and remove unrelated untracked inputs first.")
            index = subprocess.check_output([*git, "ls-files", "--stage", "-z"], env=env)
            rows = tuple(r for r in index.split(b"\0") if r)
            if not rows or any(r.split(b"\t", 1)[0].split(b" ")[-1] != b"0" for r in rows):
                raise SystemExit("Expected a complete, resolved Git index.")
            indexed = {r.split(b"\t", 1)[1] for r in rows}
            if not all(os.fsencode(p) in indexed for p in FILES):
                raise SystemExit("Docker context inputs must be tracked.")
            return len(rows), sha256(index).hexdigest()

        before = snapshot()
        result = subprocess.run(["/bin/sh", source / FILES[0]], cwd=source, env=env)
        if snapshot() != before:
            raise SystemExit("Source/index changed during Docker context qualification.")
        print(f"Indexed source: {before[0]} paths, SHA-256 {before[1]}")
        return result.returncode


if __name__ == "__main__":
    sys.exit(main())
