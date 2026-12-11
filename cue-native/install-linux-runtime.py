#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Install an offline Weaver/CUE pair into a new dedicated Linux directory."""

import argparse
import ctypes
import errno
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import struct
import tarfile
from tempfile import TemporaryDirectory

CUE_RELEASE = "v0.17.1"
TARGETS = {
    "amd64": ("x86_64", 62, "a39b0c97695069d95d276d99be0f5dbabb081d801bfdc9ba49b76efaf94e2369"),
    "arm64": ("aarch64", 183, "0d729be30d52c952ca38fc9dcb692caa09d8463fa0b64df5781312779183fbcd"),
}
LAUNCHER = b"""#!/bin/sh
set -eu
case "$0" in
    */*) ;;
    *) printf '%s\\n' 'Invoke the Weaver launcher by its installed path or PATH entry.' >&2; exit 126 ;;
esac
pair=$(CDPATH='' cd "${0%/*}" && pwd -P)
if [ ! -x "$pair/libexec/cue" ] || [ ! -x "$pair/libexec/weaver" ]; then
    printf '%s\\n' 'The installed Weaver/CUE pair is incomplete; reinstall it.' >&2
    exit 126
fi
PATH="$pair/libexec${PATH:+:$PATH}"
export PATH
exec "$pair/libexec/weaver" "$@"
"""


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def verify_elf(path, machine):
    with path.open("rb") as stream:
        header = stream.read(64)
    if len(header) != 64 or header[:7] != b"\x7fELF\x02\x01\x01":
        raise ValueError(f"{path.name}: expected a 64-bit little-endian ELF executable")
    kind, actual = struct.unpack_from("<HH", header, 16)
    if kind not in (2, 3) or actual != machine:
        raise ValueError(f"{path.name}: wrong ELF type or machine ({kind}, {actual}); expected machine {machine}")


def publish(staged, destination):
    """Publish atomically without replacing any existing path, even in a race."""
    libc = ctypes.CDLL(None, use_errno=True)
    try:
        rename = libc.renameat2
    except AttributeError as exc:
        raise OSError("atomic no-replace rename is unavailable on this Linux host") from exc
    rename.argtypes = (ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint)
    rename.restype = ctypes.c_int
    at_fdcwd, rename_noreplace = -100, 1
    if rename(at_fdcwd, os.fsencode(staged), at_fdcwd, os.fsencode(destination), rename_noreplace):
        code = ctypes.get_errno()
        if code in (errno.ENOSYS, errno.EINVAL, errno.EOPNOTSUPP):
            raise OSError("atomic no-replace rename is unavailable on this destination filesystem")
        raise OSError(code, os.strerror(code), destination)


def install(args):
    host_arch, machine, cue_archive_digest = TARGETS[args.target]
    if platform.system() != "Linux" or platform.machine() != host_arch:
        raise ValueError(f"installation requires a native linux/{args.target} host")
    destination = args.destination
    if destination.name in ("", ".", ".."):
        raise ValueError("destination must name a new dedicated directory")
    parent = destination.parent.resolve(strict=True)
    destination = parent / destination.name
    if os.path.lexists(destination):
        raise FileExistsError(f"destination already exists: {destination}")
    # All validated and installed bytes come from the same private staging tree.
    with TemporaryDirectory(prefix=".weaver-install-", dir=parent) as temp:
        scratch = Path(temp)
        staged = scratch / "pair"
        libexec = staged / "libexec"
        libexec.mkdir(parents=True)
        weaver, cue = libexec / "weaver", libexec / "cue"
        shutil.copyfile(args.weaver, weaver)
        if digest(weaver) != args.weaver_sha256:
            raise ValueError("Weaver SHA-256 mismatch")
        verify_elf(weaver, machine)
        archive = scratch / "cue.tar.gz"
        shutil.copyfile(args.cue_archive, archive)
        if digest(archive) != cue_archive_digest:
            raise ValueError(f"CUE publisher archive SHA-256 mismatch for linux/{args.target}")
        with tarfile.open(archive, "r:gz") as tar:
            members = [m for m in tar if m.name in ("cue", "./cue")]
            if len(members) != 1 or not members[0].isfile():
                raise ValueError("expected exactly one regular CUE executable in the publisher archive")
            with tar.extractfile(members[0]) as source, cue.open("xb") as output:
                shutil.copyfileobj(source, output)
        verify_elf(cue, machine)
        launcher = staged / "weaver"
        launcher.write_bytes(LAUNCHER)
        for executable in (launcher, weaver, cue):
            executable.chmod(0o755)
        # Record exactly which bytes were installed. This is not a signature.
        receipt = {
            "format": "weaver-linux-pair/v1",
            "target": f"linux/{args.target}",
            "cueVersion": CUE_RELEASE,
            "cueArchiveSha256": cue_archive_digest,
            "cueSha256": digest(cue),
            "weaverSha256": args.weaver_sha256,
            "launcherSha256": digest(launcher),
        }
        (staged / "receipt.json").write_text(json.dumps(receipt, indent=2) + "\n", encoding="utf-8")
        publish(staged, destination)
    print(destination / "weaver")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--target", required=True, choices=tuple(TARGETS))
    parser.add_argument("--weaver", required=True, type=Path, help="trusted candidate ELF (not an archive)")
    parser.add_argument("--weaver-sha256", required=True, help="expected digest from your trusted build record")
    parser.add_argument("--cue-archive", required=True, type=Path, help=f"CUE {CUE_RELEASE} Linux release tar.gz")
    parser.add_argument("destination", type=Path, help="new directory; parent must already exist")
    args = parser.parse_args()
    if not re.fullmatch("[a-f0-9]{64}", args.weaver_sha256):
        parser.error("--weaver-sha256 must contain exactly 64 lowercase hex digits")
    try:
        install(args)
    except (OSError, ValueError, tarfile.TarError) as error:
        parser.exit(1, f"Weaver installation failed: {error}\n")


if __name__ == "__main__":
    main()
