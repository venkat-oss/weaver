#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Qualify the offline static target stager without executing either target."""

import argparse
import hashlib
import json
from pathlib import Path
import struct
import subprocess
import sys
import tarfile
from tempfile import TemporaryDirectory

INSTALL = Path(__file__).with_name("install-linux-runtime.py")
STOCK_SHA = "3c1a62af71b7d5cd7285d1504a28eddbaa6e233a91632a7a4f786f7fe44c37e2"
STOCK_PREFIX = "weaver-x86_64-unknown-linux-musl"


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


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--stock-archive", required=True, type=Path)
    parser.add_argument("--cue-archive", required=True, type=Path)
    parser.add_argument("--gnu-elf", required=True, type=Path,
                        help="an amd64 GNU/Linux executable with PT_INTERP, e.g. /usr/bin/true")
    args = parser.parse_args()
    try:
        with TemporaryDirectory(prefix="weaver-static-qualification-") as temp:
            qualify(Path(temp), args)
    except (OSError, ValueError, tarfile.TarError, subprocess.SubprocessError) as error:
        parser.exit(1, f"Static staging qualification failed: {error}\n")
    print("Verified pinned static amd64 staging, provenance, licenses, and atomic refusal without target execution.")


if __name__ == "__main__":
    main()
