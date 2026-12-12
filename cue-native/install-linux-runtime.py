#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Install a native Weaver/CUE pair or stage a static Linux target pair offline."""

import argparse
from contextlib import ExitStack
import ctypes
import errno
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import stat
import struct
import subprocess
import sys
import tarfile
from tempfile import TemporaryDirectory

CUE_RELEASE = "v0.18.0"
TARGETS = {
    "amd64": ("x86_64", 62, "6f763cc20c42174344fbead70737714d63a50c3fa7ec71179e67974c4f9c5f81"),
    "arm64": ("aarch64", 183, "20b99a70821f358413318d80c956d36214aa98f61307af19130d31c3490b8451"),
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


PAIRED_STATS_PROFILE = "paired-local-v2-stats"
PAIRED_STATS_ELF = "weaver-paired-local-v2-stats"
PAIRED_STATS_PROBE = "--internal-probe-paired-local-v2-stats"
PAIRED_STATS_LAUNCHER = b"""#!/bin/sh
set -eu
case "$0" in
    */*) ;;
    *) printf '%s\\n' 'Invoke the Weaver launcher by its installed path or PATH entry.' >&2; exit 126 ;;
esac
pair=$(CDPATH='' cd "${0%/*}" && pwd -P)
exec "$pair/libexec/weaver-paired-local-v2-stats" "$@"
"""


NATIVE_STATS_PROFILE = "native-local-v2-stats"
NATIVE_STATS_ELF = "weaver-native-local-v2-stats"
NATIVE_STATS_PROBE = "--internal-probe-native-local-v2-stats"
NATIVE_STATS_LAUNCHER = PAIRED_STATS_LAUNCHER.replace(PAIRED_STATS_ELF.encode(), NATIVE_STATS_ELF.encode())
DEDICATED_PROFILES = {
    PAIRED_STATS_PROFILE: (PAIRED_STATS_ELF, PAIRED_STATS_PROBE, PAIRED_STATS_LAUNCHER),
    NATIVE_STATS_PROFILE: (NATIVE_STATS_ELF, NATIVE_STATS_PROBE, NATIVE_STATS_LAUNCHER),
}


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def verify_elf(path, machine, *, static=False):
    with path.open("rb") as stream:
        header = stream.read(64)
    if len(header) != 64 or header[:7] != b"\x7fELF\x02\x01\x01":
        raise ValueError(f"{path.name}: expected a 64-bit little-endian ELF executable")
    kind, actual = struct.unpack_from("<HH", header, 16)
    if kind not in (2, 3) or actual != machine:
        raise ValueError(f"{path.name}: wrong ELF type or machine ({kind}, {actual}); expected machine {machine}")
    if static:
        verify_static_segments(path, header)


def verify_static_segments(path, header):
    """Reject runtime linker dependencies without executing the target."""
    version, entry, phoff = struct.unpack_from("<IQQ", header, 20)
    ehsize, phsize, phnum = struct.unpack_from("<HHH", header, 52)
    with path.open("rb") as stream:
        size = os.fstat(stream.fileno()).st_size
        if (version != 1 or ehsize != 64 or phsize != 56 or not 0 < phnum < 65535
                or phoff < ehsize or phoff + phsize * phnum > size):
            raise ValueError(f"{path.name}: invalid ELF program header table")
        stream.seek(phoff)
        segments = list(struct.iter_unpack("<IIQQQQQQ", stream.read(phsize * phnum)))
        dynamic = []
        has_entry = False
        for kind, flags, offset, address, _, filesz, memsz, _ in segments:
            if offset + filesz > size:
                raise ValueError(f"{path.name}: ELF segment exceeds file size")
            if kind == 3:  # PT_INTERP
                raise ValueError(f"{path.name}: static target rejects PT_INTERP")
            if kind == 2:  # PT_DYNAMIC (including static PIE)
                dynamic.append((offset, filesz))
            if kind == 1 and flags & 1 and address <= entry < address + filesz <= address + memsz:
                has_entry = True
        if not has_entry or len(dynamic) > 1:
            raise ValueError(f"{path.name}: invalid ELF entry point or dynamic segment count")
        for offset, filesz in dynamic:
            if not filesz or filesz % 16:
                raise ValueError(f"{path.name}: invalid ELF dynamic segment size")
            stream.seek(offset)
            for _ in range(filesz // 16):
                tag, _ = struct.unpack("<qQ", stream.read(16))
                if tag == 1:  # DT_NEEDED
                    raise ValueError(f"{path.name}: static target rejects DT_NEEDED")
                if tag == 0:  # DT_NULL
                    break
            else:
                raise ValueError(f"{path.name}: unterminated ELF dynamic segment")


def copy_regular_member(tar, name, output):
    members = [m for m in tar.getmembers() if m.name in (name, f"./{name}")]
    if len(members) != 1 or not members[0].isfile():
        raise ValueError(f"expected exactly one regular {name} in the publisher archive")
    with tar.extractfile(members[0]) as source, output.open("xb") as destination:
        shutil.copyfileobj(source, destination)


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
    dedicated = DEDICATED_PROFILES.get(args.profile)
    if dedicated is not None and (args.target != "amd64" or args.stage_static_musl):
        raise ValueError(f"{args.profile} requires a GNU Linux amd64 installation")
    if platform.system() != "Linux":
        raise ValueError("staging requires a Linux host for atomic no-replace publication")
    if not args.stage_static_musl and platform.machine() != host_arch:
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
        weaver = libexec / (dedicated[0] if dedicated else "weaver")
        cue = libexec / "cue"
        shutil.copyfile(args.weaver, weaver)
        if digest(weaver) != args.weaver_sha256:
            raise ValueError("Weaver SHA-256 mismatch")
        verify_elf(weaver, machine, static=args.stage_static_musl)
        archive = scratch / "cue.tar.gz"
        shutil.copyfile(args.cue_archive, archive)
        if digest(archive) != cue_archive_digest:
            raise ValueError(f"CUE publisher archive SHA-256 mismatch for linux/{args.target}")
        with tarfile.open(archive, "r:gz") as tar:
            copy_regular_member(tar, "cue", cue)
            if args.stage_static_musl:
                licenses = staged / "licenses"
                licenses.mkdir()
                copy_regular_member(tar, "LICENSE", licenses / "cue.txt")
                shutil.copyfile(args.weaver_license, licenses / "weaver.txt")
                if not (licenses / "weaver.txt").stat().st_size:
                    raise ValueError("Weaver license file is empty")
        verify_elf(cue, machine, static=args.stage_static_musl)
        launcher = staged / "weaver"
        launcher.write_bytes(dedicated[2] if dedicated else LAUNCHER)
        for executable in (launcher, weaver, cue):
            executable.chmod(0o755)
        if dedicated:
            probe = subprocess.run(
                [weaver, dedicated[1]], cwd=scratch, env={},
                stdin=subprocess.DEVNULL, capture_output=True, timeout=10, check=False,
            )
            expected = f"{dedicated[0]}/v2\ncue-sha256:{NATIVE_STATS_CUE_SHA256}\n".encode()
            if probe.returncode or probe.stderr or probe.stdout != expected:
                raise ValueError(f"Weaver executable does not support the requested {args.profile} profile with the pinned CUE release")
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
        if dedicated:
            receipt["installationProfile"] = f"{args.profile}/v1"
        if args.stage_static_musl:
            receipt["format"] = "weaver-static-linux-pair/v1"
            receipt["weaverElf"] = "static-no-interp-or-needed"
            receipt["cueElf"] = "static-no-interp-or-needed"
            receipt["licenseSha256"] = {
                name: digest(licenses / f"{name}.txt") for name in ("cue", "weaver")
            }
        (staged / "receipt.json").write_text(json.dumps(receipt, indent=2) + "\n", encoding="utf-8")
        publish(staged, destination)
    print(destination / "weaver")


# Same pinned Linux amd64 publisher member checked in the Rust bound-CUE
# runtime, not a value taken from the installed, editable receipt.
NATIVE_STATS_CUE_SHA256 = "602b58e9e6573f5b0523dd7584027341ce70c6d397b75cb8b50913f4c008e296"


def unique_receipt(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("duplicate installed receipt field")
        result[key] = value
    return result


def inspect_native_stats(directory, trusted_weaver_sha256):
    """Check installed bytes by descriptor before selecting a launcher; do not run them."""
    if (platform.system() != "Linux" or platform.machine() != "x86_64"
            or not (os.confstr("CS_GNU_LIBC_VERSION") or "").startswith("glibc ")):
        raise ValueError("native stats preflight requires GNU Linux amd64")
    if not re.fullmatch(r"[a-f0-9]{64}", trusted_weaver_sha256):
        raise ValueError("expected independent native stats Weaver digest (64 lowercase hex digits)")
    if ".." in directory.parts or directory.anchor not in ("", "/"):
        raise ValueError("native stats preflight requires an unaliased directory path")
    root_path = directory if directory.is_absolute() else Path.cwd() / directory
    dir_flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    file_flags = os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW
    expected = {
        "format": "weaver-linux-pair/v1", "target": "linux/amd64",
        "cueVersion": CUE_RELEASE, "cueArchiveSha256": TARGETS["amd64"][2],
        "cueSha256": NATIVE_STATS_CUE_SHA256, "weaverSha256": trusted_weaver_sha256,
        "launcherSha256": hashlib.sha256(NATIVE_STATS_LAUNCHER).hexdigest(),
        "installationProfile": f"{NATIVE_STATS_PROFILE}/v1",
    }

    def checked_file(parent, name, *, contents_limit=None, executable=False):
        fd = os.open(name, file_flags, dir_fd=parent)
        with os.fdopen(fd, "rb") as stream:
            before = os.fstat(stream.fileno())
            if not stat.S_ISREG(before.st_mode) or (executable and not before.st_mode & 0o111):
                raise ValueError(f"installed {name} must be a regular executable or receipt")
            if contents_limit is None:
                checked = hashlib.file_digest(stream, "sha256").hexdigest()
            else:
                checked = stream.read(contents_limit + 1)
                if len(checked) > contents_limit:
                    raise ValueError(f"installed {name} exceeds its size limit")
            # Detect ordinary concurrent replacement without reading a second
            # object, and do not turn paths into executable handles.
            after = os.stat(name, dir_fd=parent, follow_symlinks=False)
            if (before.st_dev, before.st_ino, before.st_size, before.st_mtime_ns, before.st_ctime_ns) != (
                after.st_dev, after.st_ino, after.st_size, after.st_mtime_ns, after.st_ctime_ns
            ):
                raise ValueError(f"installed {name} changed during verification")
            return checked

    with ExitStack() as close:
        def opened_dir(name, parent=None):
            fd = os.open(name, dir_flags, dir_fd=parent)
            close.callback(os.close, fd)
            return fd

        root = opened_dir("/")
        identity = []
        for part in root_path.parts[1:]:
            child = opened_dir(part, root)
            identity.append((root, part, os.fstat(child)))
            root = child
        libexec = opened_dir("libexec", root)
        identity.append((root, "libexec", os.fstat(libexec)))
        receipt = json.loads(checked_file(root, "receipt.json", contents_limit=16384),
                             object_pairs_hook=unique_receipt)
        if receipt != expected:
            raise ValueError("installed native stats receipt does not match independently pinned role")
        for parent, name, key in ((root, "weaver", "launcherSha256"),
                                  (libexec, NATIVE_STATS_ELF, "weaverSha256"),
                                  (libexec, "cue", "cueSha256")):
            if checked_file(parent, name, executable=True) != expected[key]:
                raise ValueError(f"installed {name} digest mismatch")
        for parent, name, original in identity:
            now = os.stat(name, dir_fd=parent, follow_symlinks=False)
            if not os.path.samestat(original, now):
                raise ValueError("installed directory path changed during verification")
    return {"installationProfile": expected["installationProfile"], "target": expected["target"],
            "weaverSha256": expected["weaverSha256"], "cueSha256": expected["cueSha256"],
            "checked": "installed bytes only; neither executable was launched"}


def verify_native_stats_main(argv):
    parser = argparse.ArgumentParser(description="Verify an installed native-only Weaver/CUE pair without executing it.")
    parser.add_argument("--weaver-sha256", required=True, help="independently trusted native-only Weaver build digest")
    parser.add_argument("directory", type=Path, help="installed native-only pair directory")
    args = parser.parse_args(argv)
    try:
        result = inspect_native_stats(args.directory, args.weaver_sha256)
    except (OSError, ValueError) as error:
        parser.exit(1, f"Native stats preflight failed: {error}\n")
    print(json.dumps(result, sort_keys=True))



def main():
    if sys.argv[1:2] == ["--verify-native-stats"]:
        return verify_native_stats_main(sys.argv[2:])
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--target", required=True, choices=tuple(TARGETS))
    parser.add_argument("--weaver", required=True, type=Path, help="trusted candidate ELF (not an archive)")
    parser.add_argument("--weaver-sha256", required=True, help="expected digest from your trusted build record")
    parser.add_argument("--cue-archive", required=True, type=Path, help=f"CUE {CUE_RELEASE} Linux release tar.gz")
    parser.add_argument("--profile", choices=tuple(DEDICATED_PROFILES), help="opt into a dedicated installed profile")
    parser.add_argument("--stage-static-musl", action="store_true",
                        help="stage a static Linux artifact for the given target, without executing it")
    parser.add_argument("--weaver-license", type=Path, help="license shipped with the Weaver executable")
    parser.add_argument("destination", type=Path, help="new directory; parent must already exist")
    args = parser.parse_args()
    if not re.fullmatch("[a-f0-9]{64}", args.weaver_sha256):
        parser.error("--weaver-sha256 must contain exactly 64 lowercase hex digits")
    if args.stage_static_musl != (args.weaver_license is not None):
        parser.error("--stage-static-musl and --weaver-license must be supplied together")
    try:
        install(args)
    except (OSError, ValueError, tarfile.TarError, subprocess.SubprocessError) as error:
        parser.exit(1, f"Weaver installation failed: {error}\n")


if __name__ == "__main__":
    main()
