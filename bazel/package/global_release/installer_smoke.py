# SPDX-License-Identifier: Apache-2.0
"""Run the e7 installer version smoke against exactly one Bazel-staged tree."""

import argparse
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
import os
from pathlib import Path
import platform
import shutil
import subprocess
from tempfile import TemporaryDirectory
from threading import Thread

from assemble import INSTALLERS, verify_tree


def smoke(tree):
    version = verify_tree(tree)
    system = platform.system()
    if system == "Windows":
        exe = shutil.which("pwsh") or shutil.which("powershell")
        if not exe:
            raise RuntimeError("PowerShell is required for the Windows installer smoke")
        invocation = [exe, "-NoProfile", "-NonInteractive", "-File", str(tree / INSTALLERS["powershell"])]
        binary = "weaver.exe"
    elif system in ("Darwin", "Linux"):
        invocation = ["/bin/sh", str(tree / INSTALLERS["shell"])]
        binary = "weaver"
    else:
        raise RuntimeError("run on the corresponding native desktop/Linux release host")
    env = {
        k: v for k, v in os.environ.items()
        if not k.upper().startswith("WEAVER_") and k.upper() not in {
            "CARGO_HOME", "GH_TOKEN", "GITHUB_TOKEN", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY",
            "INSTALLER_NO_MODIFY_PATH",
        }
    }
    handler = partial(SimpleHTTPRequestHandler, directory=tree)
    with TemporaryDirectory(prefix="weaver-installer-smoke-") as tmp, ThreadingHTTPServer(("127.0.0.1", 0), handler) as server:
        root = Path(tmp)
        env.update({
            "HOME": str(root), "USERPROFILE": str(root), "XDG_CONFIG_HOME": str(root),
            "CARGO_HOME": str(root / ".cargo"), "WEAVER_NO_MODIFY_PATH": "1",
            "WEAVER_DOWNLOAD_URL": f"http://127.0.0.1:{server.server_port}",
            "NO_PROXY": "127.0.0.1,localhost",
        })
        thread = Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            # Run only reviewed caller-supplied scripts, in a disposable
            # native worker without outbound network or release credentials.
            subprocess.run(invocation, cwd=root, env=env, check=True, timeout=120)
            program = root / ".cargo" / "bin" / binary
            result = subprocess.run(
                [str(program), "--version"], cwd=root, env=env,
                check=True, timeout=60, capture_output=True, text=True,
            )
            if result.stdout.strip() != f"weaver {version}":
                raise ValueError(f"installed version mismatch: {result.stdout!r}")
        finally:
            server.shutdown()
            thread.join()
    return version


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("staged_tree", type=Path)
    args = parser.parse_args()
    path = args.staged_tree.resolve(strict=True)
    print(f"Installed Weaver {smoke(path)} from staged candidate")
