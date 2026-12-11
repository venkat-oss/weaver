#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Qualify the offline static target stager without executing either target."""

import argparse
import hashlib
import json
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tarfile
from tempfile import TemporaryDirectory

INSTALL = Path(__file__).with_name("install-linux-runtime.py")
STOCK_SHA = "3c1a62af71b7d5cd7285d1504a28eddbaa6e233a91632a7a4f786f7fe44c37e2"
STOCK_PREFIX = "weaver-x86_64-unknown-linux-musl"
# Explicit amd64 GNU shell fixture; not a portable claim about its libc.
FIXTURE_TARGET = "linux/amd64"
FIXTURE_FILES = ("/bin/sh", "/lib64/ld-linux-x86-64.so.2", "/lib/x86_64-linux-gnu/libc.so.6")


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def require(condition, message):
    if not condition:
        raise ValueError(message)


def qualify(root, args):
    require(digest(args.stock_archive) == STOCK_SHA, "wrong pinned stock archive bytes")
    stock = root / "stock"
    license_path = root / "LICENSE"
    with tarfile.open(args.stock_archive, "r:xz") as archive:
        for name, output in (("weaver", stock), ("LICENSE", license_path)):
            member = archive.getmember(f"{STOCK_PREFIX}/{name}")
            require(member.isfile(), f"expected pinned regular stock {name}")
            output.write_bytes(archive.extractfile(member).read())

    def stage(path, code=0, diagnostic=b"", *, binary=stock, archive=args.cue_archive,
              target="amd64", license_file=license_path):
        result = subprocess.run(
            [sys.executable, INSTALL, "--stage-static-musl", "--target", target,
             "--weaver", binary, "--weaver-sha256", digest(binary), "--weaver-license",
             license_file, "--cue-archive", archive, path],
            capture_output=True, timeout=45,
        )
        require(result.returncode == code and diagnostic in result.stderr, result)
        if code:
            require(not result.stdout, "refusal emitted a staged artifact path")
        return result

    good = root / "staged pair"
    stage(good)
    receipt = json.loads((good / "receipt.json").read_text())
    require(receipt["format"] == "weaver-static-linux-pair/v1"
            and receipt["target"] == "linux/amd64"
            and receipt["weaverSha256"] == digest(stock) == digest(good / "libexec/weaver")
            and receipt["cueArchiveSha256"] == digest(args.cue_archive)
            and receipt["cueSha256"] == digest(good / "libexec/cue")
            and receipt["launcherSha256"] == digest(good / "weaver")
            and receipt["weaverElf"] == receipt["cueElf"] == "static-no-interp-or-needed",
            "receipt does not describe exact staged bytes")
    with tarfile.open(args.cue_archive, "r:gz") as archive:
        require(archive.extractfile("LICENSE").read() == (good / "licenses/cue.txt").read_bytes(),
                "CUE license bytes differ from publisher archive")
    require((good / "licenses/weaver.txt").read_bytes() == license_path.read_bytes(),
            "Weaver license bytes differ from pinned archive")
    require(receipt["licenseSha256"] == {
        name: digest(good / "licenses" / f"{name}.txt") for name in ("cue", "weaver")
    }, "license receipt mismatch")

    before = {p.relative_to(good): (digest(p), p.stat().st_ino) for p in good.rglob("*") if p.is_file()}
    stage(good, 1, b"destination already exists")
    require(before == {p.relative_to(good): (digest(p), p.stat().st_ino)
                       for p in good.rglob("*") if p.is_file()}, "retry altered staged content")

    absent = root / "absent"
    stage(absent, 1, b"static target rejects PT_INTERP", binary=args.gnu_elf)
    stage(absent, 1, b"wrong ELF type or machine", target="arm64")
    corrupt = root / "bad-cue.tar.gz"
    corrupt.write_bytes(b"invalid archive")
    stage(absent, 1, b"CUE publisher archive SHA-256 mismatch", archive=corrupt)
    empty = root / "empty-license"
    empty.touch()
    stage(absent, 1, b"Weaver license file is empty", license_file=empty)

    # The pinned static PIE has no PT_INTERP but does have PT_DYNAMIC.
    # Replacing one dynamic tag must trigger the independent DT_NEEDED guard.
    data = bytearray(stock.read_bytes())
    phoff, = struct.unpack_from("<Q", data, 32)
    phsize, phnum = struct.unpack_from("<HH", data, 54)
    dynamic, = [struct.unpack_from("<Q", data, ph + 8)[0]
                for ph in range(phoff, phoff + phsize * phnum, phsize)
                if struct.unpack_from("<I", data, ph)[0] == 2]
    struct.pack_into("<qQ", data, dynamic, 1, 0)
    modified = root / "with-needed"
    modified.write_bytes(data)
    stage(absent, 1, b"static target rejects DT_NEEDED", binary=modified)

    require(not absent.exists() and not list(root.glob(".weaver-install-*")),
            "a refusal published output or left a staging directory")
    if args.namespace_smoke:
        qualify_namespace(root, good, receipt)


def qualify_namespace(root, pair, receipt):
    require(receipt["target"] == FIXTURE_TARGET, "local shell fixture is only for linux/amd64")
    rootfs = root / "rootfs"
    for path in FIXTURE_FILES:
        src = Path(path)
        with src.open("rb") as stream:
            header = stream.read(20)
        require(len(header) == 20 and header[:7] == b"\x7fELF\x02\x01\x01"
                and struct.unpack_from("<H", header, 18)[0] == 62,
                f"not an amd64 shell fixture component: {path}")
        destination = rootfs / src.relative_to("/")
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(src, destination)
    (rootfs / "tmp").mkdir()
    staged = rootfs / "opt" / "weaver"
    staged.parent.mkdir()
    shutil.copytree(pair, staged)
    version = b"weaver 0.29.0"
    # The outer unshare creates the network namespace. No bwrap netlink
    # operation, ambient host executable, or registry credential is needed.
    wrapper = ["unshare", "--user", "--map-root-user", "--net",
               "bwrap", "--unshare-user", "--unshare-pid", "--unshare-ipc",
               "--unshare-uts", "--die-with-parent", "--uid", "65532", "--gid", "65532",
               "--clearenv", "--setenv", "PATH", "/bin", "--setenv", "HOME", "/tmp",
               "--setenv", "CUE_REGISTRY", "none", "--ro-bind", str(rootfs), "/",
               "--tmpfs", "/tmp", "--chdir", "/tmp"]

    def run(*argv, code=0):
        result = subprocess.run([*wrapper, *argv], capture_output=True, timeout=30)
        require(result.returncode == code, result)
        return result

    launcher = "/opt/weaver/weaver"
    require(run(launcher, "--version").stdout.strip() == version, "launcher version mismatch")
    # No host executables or writable app root. CUE can still use tmpfs.
    payload = run("/bin/sh", "-c",
                  'set -eu; test ! -w /opt/weaver; '
                  'printf "counter: 9007199254740993\\n" > /tmp/input.cue; '
                  '/opt/weaver/libexec/cue export /tmp/input.cue').stdout
    require(json.loads(payload) == {"counter": 9007199254740993}, "namespace CUE payload changed")
    (staged / "libexec" / "cue").unlink()
    refusal = run(launcher, "--version", code=126)
    require(not refusal.stdout and b"pair is incomplete" in refusal.stderr,
            "missing paired runtime must refuse before target execution")
    print("Verified network-isolated nonroot namespace smoke (not OCI, Alpine, or candidate Weaver).")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--stock-archive", required=True, type=Path)
    parser.add_argument("--cue-archive", required=True, type=Path)
    parser.add_argument("--gnu-elf", required=True, type=Path,
                        help="an amd64 GNU/Linux executable with PT_INTERP, e.g. /usr/bin/true")
    parser.add_argument("--namespace-smoke", action="store_true",
                        help="also run the explicit amd64 GNU shell fixture with unshare and bwrap")
    args = parser.parse_args()
    try:
        with TemporaryDirectory(prefix="weaver-static-qualification-") as temp:
            qualify(Path(temp), args)
    except (OSError, ValueError, tarfile.TarError, subprocess.SubprocessError) as error:
        parser.exit(1, f"Static staging qualification failed: {error}\n")
    print("Verified pinned static amd64 staging, provenance, licenses, and atomic refusal.")
    if not args.namespace_smoke:
        print("Structural staging did not execute either target.")


if __name__ == "__main__":
    main()
