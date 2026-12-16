# SPDX-License-Identifier: Apache-2.0
import hashlib
from pathlib import Path
import struct
import tarfile
from tempfile import TemporaryDirectory
import unittest
import zipfile

from release_archive import LINUX_TARGETS, MAC_CPUS, WIN_TARGET, package


DOCS = ("README.md", "LICENSE", "CHANGELOG.md")


def linux_fixture(machine, interpreter=None, needed=False):
    # ELF-shaped archive controls; these bytes are never executed.
    pair = struct.pack("<qQ", 1, 0) if needed else b""
    dyn = pair + struct.pack("<qQ", 0, 0)
    count = 2 + (interpreter is not None)
    offset = 64 + 56 * count
    size = offset + len(dyn) + len(interpreter or b"")
    entry = 0x400000
    header = struct.pack(
        "<16sHHIQQQIHHHHHH", b"\x7fELF\x02\x01\x01", 3, machine, 1, entry, 64, 0, 0,
        64, 56, count, 0, 0, 0,
    )
    load = struct.pack("<IIQQQQQQ", 1, 5, 0, entry, 0, size, size, 4096)
    dynamic = struct.pack("<IIQQQQQQ", 2, 4, offset, 0, 0, len(dyn), len(dyn), 8)
    interp = b""
    if interpreter is not None:
        interp = struct.pack("<IIQQQQQQ", 3, 4, offset + len(dyn), 0, 0,
                             len(interpreter), len(interpreter), 1)
    return header + load + dynamic + interp + dyn + (interpreter or b"")


def executable_header(target):
    if target in LINUX_TARGETS:
        machine, interpreter = LINUX_TARGETS[target]
        return linux_fixture(machine, interpreter, needed=interpreter is not None)
    if target in MAC_CPUS:
        return struct.pack("<4sIII48x", b"\xcf\xfa\xed\xfe", MAC_CPUS[target], 0, 2)
    return struct.pack("<2s58xI", b"MZ", 64) + struct.pack(
        "<4sHHIIIHHH", b"PE\0\0", 0x8664, 0, 0, 0, 0, 2, 2, 0x20B
    )


class ReleaseArchiveTest(unittest.TestCase):
    def test_layout_and_replay(self):
        for target in (*MAC_CPUS, WIN_TARGET, *LINUX_TARGETS):
            with self.subTest(target=target), TemporaryDirectory() as directory:
                root = Path(directory)
                docs = [root / name for name in DOCS]
                for path in docs:
                    path.write_bytes(path.name.encode("ascii"))
                binary = root / "candidate"
                binary.write_bytes(executable_header(target))
                base = f"weaver-{target}"
                name = base + (".zip" if target == WIN_TARGET else ".tar.xz")
                (root / "replay").mkdir()
                output, repeat = root / name, root / "replay" / name
                checksum = output.with_name(name + ".sha256")
                repeat_checksum = repeat.with_name(name + ".sha256")
                package(target, output, checksum, binary, *docs)
                package(target, repeat, repeat_checksum, binary, *docs)
                content = output.read_bytes()
                summed = hashlib.sha256(content).hexdigest()
                self.assertEqual(checksum.read_text(), f"{summed} *{name}\n")
                self.assertEqual(content, repeat.read_bytes())
                self.assertEqual(checksum.read_bytes(), repeat_checksum.read_bytes())
                if target == WIN_TARGET:
                    with zipfile.ZipFile(output) as archive:
                        self.assertEqual(set(archive.namelist()), {*DOCS, "weaver.exe"})
                        self.assertEqual(archive.read("weaver.exe"), binary.read_bytes())
                else:
                    with tarfile.open(output) as archive:
                        self.assertEqual(set(archive.getnames()),
                                         {base, *(f"{base}/{item}" for item in (*DOCS, "weaver"))})
                        self.assertEqual(archive.getmember(f"{base}/weaver").mode, 0o755)
                        with archive.extractfile(f"{base}/weaver") as stream:
                            self.assertEqual(stream.read(), binary.read_bytes())

    def test_linux_machine_loader_and_dependencies_fail_before_output(self):
        gnu, musl = "x86_64-unknown-linux-gnu", "x86_64-unknown-linux-musl"
        x64, loader = LINUX_TARGETS[gnu]
        arm, arm_loader = LINUX_TARGETS["aarch64-unknown-linux-gnu"]
        for target, payload, hint in (
            (gnu, linux_fixture(arm, arm_loader, True), "ELF64"),
            (gnu, linux_fixture(x64, loader.replace(b"linux", b"other"), True), "wrong glibc"),
            (gnu, linux_fixture(x64), "glibc PT_INTERP"),
            (gnu, linux_fixture(x64, loader), "requires DT_NEEDED"),
            (musl, linux_fixture(x64, loader, True), "rejects PT_INTERP"),
            (musl, linux_fixture(x64, None, True), "rejects DT_NEEDED"),
        ):
            with self.subTest(target=target, hint=hint), TemporaryDirectory() as directory:
                root = Path(directory)
                binary = root / "candidate"
                binary.write_bytes(payload)
                output = root / f"weaver-{target}.tar.xz"
                checksum = output.with_name(output.name + ".sha256")
                with self.assertRaisesRegex(ValueError, hint):
                    package(target, output, checksum, binary, *([binary] * 3))
                self.assertFalse(output.exists())
                self.assertFalse(checksum.exists())

    def test_wrong_architecture_produces_no_output(self):
        for target in ("aarch64-apple-darwin", WIN_TARGET):
            with self.subTest(target=target), TemporaryDirectory() as directory:
                root = Path(directory)
                binary = root / "wrong"
                binary.write_bytes(executable_header("x86_64-apple-darwin"))
                output, checksum = root / "absent", root / "absent.sha256"
                with self.assertRaises(ValueError):
                    package(target, output, checksum, binary, *([binary] * 3))
                self.assertFalse(output.exists())
                self.assertFalse(checksum.exists())


if __name__ == "__main__":
    unittest.main()
