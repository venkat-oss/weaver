# SPDX-License-Identifier: Apache-2.0
"""Assemble the stock standalone archive layout from one target's Weaver."""
import argparse
import hashlib
from pathlib import Path
import shutil
import stat
import struct
import tarfile
import zipfile


MAC_CPUS = {"aarch64-apple-darwin": 0x0100000C, "x86_64-apple-darwin": 0x01000007}
WIN_TARGET = "x86_64-pc-windows-msvc"
LINUX_ARCHES = {
    "aarch64": (183, b"/lib/ld-linux-aarch64.so.1\x00"),
    "x86_64": (62, b"/lib64/ld-linux-x86-64.so.2\x00"),
}
LINUX_TARGETS = {
    f"{arch}-unknown-linux-{abi}": (machine, interpreter if abi == "gnu" else None)
    for arch, (machine, interpreter) in LINUX_ARCHES.items()
    for abi in ("gnu", "musl")
}
TARGETS = (*MAC_CPUS, WIN_TARGET, *LINUX_TARGETS)


def verify_linux(stream, header, size, target):
    """Check machine, dynamic GNU loader vs dependency-free static linkage."""
    machine, expected_interp = LINUX_TARGETS[target]
    kind, actual, version, entry, phoff = struct.unpack_from("<HHIQQ", header, 16)
    ehsize, phsize, phnum = struct.unpack_from("<HHH", header, 52)
    if (header[:7] != b"\x7fELF\x02\x01\x01" or header[7] not in (0, 3)
            or version != 1 or actual != machine or kind not in (2, 3)):
        raise ValueError(f"expected little-endian executable ELF64 for {target}")
    if ehsize != 64 or phsize != 56 or not 0 < phnum < 65535 or not ehsize <= phoff <= size - phsize * phnum:
        raise ValueError("invalid ELF program header table")
    stream.seek(phoff)
    table = stream.read(phsize * phnum)
    if len(table) != phsize * phnum:
        raise ValueError("truncated ELF program header table")
    interp, dynamic, executable = [], [], False
    for ptype, flags, offset, address, _, length, memory, _ in struct.iter_unpack("<IIQQQQQQ", table):
        if offset + length > size:
            raise ValueError("ELF segment exceeds the executable bytes")
        if ptype == 1 and flags & 1 and address <= entry < address + length <= address + memory:
            executable = True
        if ptype == 3:
            interp.append((offset, length))
        elif ptype == 2:
            dynamic.append((offset, length))
    if not executable or len(dynamic) > 1:
        raise ValueError("invalid ELF entry point or dynamic segment count")
    if expected_interp is None:
        if interp:
            raise ValueError("static musl archive rejects PT_INTERP")
    else:
        if len(interp) != 1 or interp[0][1] != len(expected_interp):
            raise ValueError("GNU archive requires its canonical glibc PT_INTERP")
        stream.seek(interp[0][0])
        if stream.read(len(expected_interp)) != expected_interp:
            raise ValueError("GNU archive has the wrong glibc PT_INTERP")
    needed = False
    for offset, length in dynamic:
        if not 0 < length <= 1048576 or length % 16:
            raise ValueError("invalid ELF dynamic segment size")
        stream.seek(offset)
        for tag, _value in struct.iter_unpack("<qQ", stream.read(length)):
            if tag == 0:
                break
            needed |= tag == 1
        else:
            raise ValueError("unterminated ELF dynamic segment")
    if needed != (expected_interp is not None):
        raise ValueError("GNU archive requires DT_NEEDED; static musl archive rejects DT_NEEDED")


def verify_executable(path, target):
    with path.open("rb") as stream:
        header = stream.read(64)
        if len(header) < 64:
            raise ValueError(f"{path.name}: executable header is truncated")
        if target in LINUX_TARGETS:
            verify_linux(stream, header, path.stat().st_size, target)
        elif target in MAC_CPUS:
            magic, cpu, _, kind = struct.unpack_from("<4sIII", header)
            if magic != b"\xcf\xfa\xed\xfe" or cpu != MAC_CPUS[target] or kind != 2:
                raise ValueError(f"{path.name}: expected a thin 64-bit Mach-O executable for {target}")
        elif target == WIN_TARGET:
            offset, = struct.unpack_from("<I", header, 60)
            if header[:2] != b"MZ" or not 64 <= offset <= path.stat().st_size - 26:
                raise ValueError(f"{path.name}: invalid PE executable header")
            stream.seek(offset)
            pe, cpu, _, _, _, _, opt_size, flags, opt_magic = struct.unpack(
                "<4sHHIIIHHH", stream.read(26)
            )
            if (pe != b"PE\0\0" or cpu != 0x8664 or opt_magic != 0x20B or opt_size < 2
                    or offset + 24 + opt_size > path.stat().st_size
                    or flags & 0x2002 != 0x0002):
                raise ValueError(f"{path.name}: expected a PE32+ AMD64 executable image, not a DLL")
        else:
            raise ValueError(f"unsupported standalone archive target: {target}")


def tar_member(output, name, mode, path=None):
    member = tarfile.TarInfo(name)
    member.mode = mode
    if path is None:
        member.type = tarfile.DIRTYPE
        output.addfile(member)
    else:
        member.size = path.stat().st_size
        with path.open("rb") as source:
            output.addfile(member, source)


def zip_member(output, name, mode, path):
    member = zipfile.ZipInfo(name)
    member.create_system = 0
    member.external_attr = (stat.S_IFREG | mode) << 16
    member.compress_type = zipfile.ZIP_DEFLATED
    member.file_size = path.stat().st_size
    with path.open("rb") as source, output.open(member, "w") as dest:
        shutil.copyfileobj(source, dest)


def package(target, output, checksum, binary, readme, license_file, changelog):
    verify_executable(binary, target)
    entries = {"README.md": readme, "LICENSE": license_file, "CHANGELOG.md": changelog}
    if any(not file.is_file() or file.stat().st_size == 0 for file in entries.values()):
        raise ValueError("release documentation inputs must be nonempty files")
    base = "weaver-" + target
    suffix = ".zip" if target == WIN_TARGET else ".tar.xz"
    if output.name != base + suffix or checksum.name != output.name + ".sha256":
        raise ValueError("release output names must match the published per-target contract")
    if target == WIN_TARGET:
        entries["weaver.exe"] = binary
        with zipfile.ZipFile(output, "x") as archive:
            for name, path in sorted(entries.items()):
                zip_member(archive, name, 0o644, path)
    else:
        with output.open("xb") as raw, tarfile.open(
            fileobj=raw, mode="w:xz", format=tarfile.USTAR_FORMAT
        ) as archive:
            tar_member(archive, base, 0o755)
            tar_member(archive, base + "/weaver", 0o755, binary)
            for name, path in sorted(entries.items()):
                tar_member(archive, base + "/" + name, 0o644, path)
    with output.open("rb") as source:
        hexsum = hashlib.file_digest(source, "sha256").hexdigest()
    with checksum.open("x", encoding="ascii", newline="\n") as dest:
        dest.write(f"{hexsum} *{output.name}\n")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--target", choices=TARGETS, required=True)
    for argument in ("output", "checksum", "binary", "readme", "license", "changelog"):
        parser.add_argument("--" + argument, type=Path, required=True)
    args = parser.parse_args()
    package(args.target, args.output, args.checksum, args.binary, args.readme, args.license, args.changelog)
