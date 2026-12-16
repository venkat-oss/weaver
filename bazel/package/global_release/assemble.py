# SPDX-License-Identifier: Apache-2.0
"""Assemble the existing Weaver release and installer-smoke filename contract."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
from tempfile import TemporaryDirectory


TARGETS = (
    "aarch64-apple-darwin",
    "aarch64-unknown-linux-gnu",
    "aarch64-unknown-linux-musl",
    "x86_64-apple-darwin",
    "x86_64-pc-windows-msvc",
    "x86_64-unknown-linux-gnu",
    "x86_64-unknown-linux-musl",
)
WINDOWS = "x86_64-pc-windows-msvc"
ARCHIVES = {target: f"weaver-{target}" + (".zip" if target == WINDOWS else ".tar.xz") for target in TARGETS}
INSTALLERS = {"shell": "weaver-installer.sh", "powershell": "weaver-installer.ps1", "msi": f"weaver-{WINDOWS}.msi"}
SOURCE = "source.tar.gz"
MANIFEST = "global-dist-manifest.json"
SUMS = "sha256.sum"
SCHEMA = "weaver-bazel-installer-smoke/v1"
MAX_INSTALLER_BYTES = 1024 * 1024
VERSION = re.compile(r"(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)(?:-[A-Za-z0-9]+(?:[.-][A-Za-z0-9]+)*)?")


def sha(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def inputs_by_kind(expected, provided):
    inputs = {}
    for kind, path in provided:
        if kind not in expected:
            raise ValueError(f"unknown or unsafe release input kind: {kind!r}")
        if kind in inputs:
            raise ValueError(f"duplicate release input kind: {kind}")
        if path.name != expected[kind]:
            raise ValueError(f"{kind}: expected basename {expected[kind]!r}, got {path.name!r}")
        if ".." in path.parts or "\\" in path.name:
            raise ValueError(f"release input path escapes its input directory: {path}")
        if not path.is_file() or not path.stat().st_size:
            raise ValueError(f"release input must be a nonempty regular file: {path}")
        inputs[kind] = path
    if missing := expected.keys() - inputs.keys():
        raise ValueError(f"missing release inputs: {', '.join(sorted(missing))}")
    return inputs


def checked_inputs(archives, installers, source):
    target_inputs = inputs_by_kind(ARCHIVES, archives)
    installer_inputs = inputs_by_kind(INSTALLERS, installers)
    (source,) = inputs_by_kind({"source": SOURCE}, [("source", source)]).values()
    paths = [*target_inputs.values(), *installer_inputs.values(), source]
    if len({p.resolve(strict=True) for p in paths}) != len(paths):
        raise ValueError("duplicate canonical release input file")
    # Logical output names never derive from paths. Generated names cannot be
    # injected by a target archive, extra installer, or operator path.
    files = {ARCHIVES[t]: p for t, p in target_inputs.items()}
    files.update({INSTALLERS[k]: p for k, p in installer_inputs.items()})
    files[SOURCE] = source
    return files


def script_text(path):
    if not 0 < path.stat().st_size <= MAX_INSTALLER_BYTES:
        raise ValueError(f"invalid installer script size: {path.name}")
    return path.read_text(encoding="utf-8-sig")


def verify_supplied_installers(files, digests, version):
    shell = script_text(files[INSTALLERS["shell"]])
    powershell = script_text(files[INSTALLERS["powershell"]])
    if re.findall(r'^APP_VERSION="([^"\n]+)"$', shell, re.M) != [version]:
        raise ValueError("shell installer version does not match the release")
    if re.findall(r"^\$app_version\s*=\s*'([^'\n]+)'$", powershell, re.M) != [version]:
        raise ValueError("PowerShell installer version does not match the release")
    for name in ARCHIVES.values():
        pattern = rf'^\s*"{re.escape(name)}"\)\n\s*_arch="[^"\n]+"\n\s*_zip_ext="[^"\n]+"\n\s*_checksum_style="sha256"\n\s*_checksum_value="([0-9a-f]{{64}})"$'
        if re.findall(pattern, shell, re.M) != [digests[name]]:
            raise ValueError(f"shell installer archive digest does not match: {name}")
    windows = re.findall(r'^\s*"artifact_name"\s*=\s*"([^"\n]+)"$', powershell, re.M)
    if not windows or set(windows) != {ARCHIVES[WINDOWS]}:
        raise ValueError("PowerShell installer target does not match the published Windows archive")


def checksum_line(name, digest):
    return f"{digest} *{name}\n"


def write_generated(directory, name, content):
    path = directory / name
    path.write_bytes(content.encode("utf-8"))
    path.chmod(0o644)
    os.utime(path, (0, 0))


def assemble(output, version, archives, installers, source, *, allow_empty_tree=False):
    if ".." in output.parts:
        raise ValueError("release output path contains a parent escape")
    if not VERSION.fullmatch(version):
        raise ValueError("invalid release version")
    if os.path.lexists(output) and not (
        allow_empty_tree and not output.is_symlink() and output.is_dir() and not any(output.iterdir())
    ):
        raise FileExistsError(f"release destination already exists: {output}")
    files = checked_inputs(archives, installers, source)
    hashes = {name: sha(path) for name, path in files.items()}
    verify_supplied_installers(files, hashes, version)
    entries_with_sidecars = sorted({*ARCHIVES.values(), SOURCE, INSTALLERS["msi"]})
    digest_lines = [checksum_line(name, hashes[name]) for name in entries_with_sidecars]
    manifest = {
        "format": SCHEMA, "announcement_tag": "v" + version,
        "archives": dict(sorted(ARCHIVES.items())), "installers": dict(sorted(INSTALLERS.items())),
        "sha256": dict(sorted(hashes.items())),
    }
    with TemporaryDirectory(prefix=".weaver-release-", dir=output.parent) as workspace:
        stage = Path(workspace) / "release"
        stage.mkdir(mode=0o755)
        for name, path in sorted(files.items()):
            member = stage / name
            shutil.copyfile(path, member)
            if sha(member) != hashes[name]:
                raise ValueError(f"release input changed during staging: {name}")
            member.chmod(0o755 if name == INSTALLERS["shell"] else 0o644)
            os.utime(member, (0, 0))
        for name, line in zip(entries_with_sidecars, digest_lines, strict=True):
            write_generated(stage, name + ".sha256", line + "\n")
        write_generated(stage, SUMS, "".join(digest_lines) + "\n")
        write_generated(stage, MANIFEST, json.dumps(manifest, sort_keys=True, indent=2) + "\n")
        os.utime(stage, (0, 0))
        # Bazel may pre-create its declared tree in an isolated sandbox.
        if os.path.lexists(output):
            if not allow_empty_tree or output.is_symlink() or not output.is_dir() or any(output.iterdir()):
                raise FileExistsError(f"release destination already exists: {output}")
            output.rmdir()
        stage.rename(output)


def verify_tree(directory):
    manifest = json.loads((directory / MANIFEST).read_text(encoding="utf-8"))
    tag = manifest.get("announcement_tag", "")
    if (manifest.get("format") != SCHEMA or not tag.startswith("v") or not VERSION.fullmatch(tag[1:])
            or manifest.get("archives") != ARCHIVES or manifest.get("installers") != INSTALLERS):
        raise ValueError("not the expected staged installer-smoke tree")
    checksummed = sorted({*ARCHIVES.values(), SOURCE, INSTALLERS["msi"]})
    names = {*ARCHIVES.values(), *INSTALLERS.values(), SOURCE}
    required = names | {name + ".sha256" for name in checksummed} | {SUMS, MANIFEST}
    if {p.name for p in directory.iterdir()} != required:
        raise ValueError("unexpected or missing staged release output")
    if any(not (directory / name).is_file() or (directory / name).is_symlink() for name in required):
        raise ValueError("staged release must consist of regular files")
    hashes = {name: sha(directory / name) for name in names}
    if hashes != manifest.get("sha256"):
        raise ValueError("staged release file digests do not match the smoke manifest")
    expected = {name: checksum_line(name, hashes[name]) for name in checksummed}
    for name, line in expected.items():
        if (directory / (name + ".sha256")).read_bytes() != (line + "\n").encode():
            raise ValueError(f"bad staged checksum: {name}")
    if (directory / SUMS).read_bytes() != ("".join(expected.values()) + "\n").encode():
        raise ValueError("bad staged aggregate checksum")
    verify_supplied_installers({name: directory / name for name in names}, hashes, tag[1:])
    return tag[1:]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--verify-tree", type=Path)
    parser.add_argument("--output", type=Path)
    parser.add_argument("--version")
    parser.add_argument("--source", type=Path)
    parser.add_argument("--archive", nargs=2, action="append", default=[])
    parser.add_argument("--installer", nargs=2, action="append", default=[])
    parser.add_argument("--bazel-output-tree", action="store_true")
    args = parser.parse_args()
    if args.verify_tree is not None:
        print(verify_tree(args.verify_tree))
    elif args.output and args.version and args.source:
        assemble(args.output, args.version,
                 [(kind, Path(path)) for kind, path in args.archive],
                 [(kind, Path(path)) for kind, path in args.installer], args.source,
                 allow_empty_tree=args.bazel_output_tree)
    else:
        parser.error("assemble needs --output, --version, --source and all named inputs")


if __name__ == "__main__":
    main()
