# SPDX-License-Identifier: Apache-2.0
"""Compare generated CLI documentation and schemas without mutating the checkout."""

import difflib
import os
from pathlib import Path
import subprocess
import sys
import tempfile

from python.runfiles import runfiles


def verify(weaver: Path, command: str, snapshot: Path, root: Path) -> bool:
    expected = snapshot.read_bytes()
    args = [str(weaver), "--quiet"]
    if command == "markdown-help":
        actual = subprocess.run(
            [*args, command], cwd=root, check=True, stdout=subprocess.PIPE,
        ).stdout
    else:
        output = root / snapshot.name
        subprocess.run(
            [*args, "registry", "json-schema", "-j", command, "-o", str(output)],
            cwd=root,
            check=True,
        )
        actual = output.read_bytes()

    if actual == expected:
        return True
    delta = difflib.diff_bytes(
        difflib.unified_diff,
        expected.splitlines(keepends=True),
        actual.splitlines(keepends=True),
        fromfile=os.fsencode(snapshot.name),
        tofile=os.fsencode(f"generated/{snapshot.name}"),
    )
    sys.stderr.buffer.writelines(delta)
    return False


def main() -> int:
    locator = runfiles.Create()
    if locator is None:
        raise SystemExit("Missing Bazel runfiles")
    weaver_runfile, command, snapshot_runfile = sys.argv[1:]
    weaver = Path(locator.Rlocation(weaver_runfile)).absolute()
    snapshot = Path(locator.Rlocation(snapshot_runfile)).absolute()
    with tempfile.TemporaryDirectory(dir=os.getenv("TEST_TMPDIR")) as tmp:
        return 0 if verify(weaver, command, snapshot, Path(tmp)) else 1


if __name__ == "__main__":
    sys.exit(main())
