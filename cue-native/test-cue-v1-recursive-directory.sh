#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
exec python3 - "${1:-}" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

mode = sys.argv[1]
assert mode in ("", "--oracle-only")
root = Path.cwd()
stock = Path(shutil.which(os.environ.get("WEAVER", "weaver"))).resolve()
native = None if mode else Path(os.environ["WEAVER_CLI"]).resolve()
fixture = Path(os.environ["WEAVER_SEMCONV_V140"]).resolve()
cue = os.environ.get("CUE", "cue")
pin = "7fe537301d17919af7d7eb65b32e9be35da2c497"
assert subprocess.check_output([stock, "--version"]) == b"weaver 0.29.0\n"

# The fixture has two different registry.yaml files; both original directory
# identities must survive the source snapshot, including the nested deprecations.
files = {
    "android/registry.yaml": "d420444c93ad50922a6dfc5fd68ea59daa63dae507e1902978781856f8177062",
    "android/deprecated/registry-deprecated.yaml": "8757c55541aa214bcbaaec00de5d59697b60dcd8dccacf2a31f05ea04b65a766",
    "error/registry.yaml": "2821f855ea3bc28bb6851dd4e11e51956878d991e1c7c9c781cd0fb5a2eeaa68",
}

with tempfile.TemporaryDirectory(prefix="weaver-v1-recursive-directory-") as temporary:
    work = Path(temporary).resolve()
    source = work / "registry"
    config = work / "empty.toml"
    config.touch()
    manifest = source / "manifest.yaml"
    flags = ("--cue-v1-directory", "--cue-v1-recursive", "--skip-policies")
    flat = ("--cue-v1-directory", "--skip-policies")

    for relative, digest in reversed(list(files.items())):
        model = source / relative
        model.parent.mkdir(parents=True, exist_ok=True)
        original = subprocess.check_output(["git", "-C", fixture, "show", f"{pin}:model/{relative}"])
        assert hashlib.sha256(original).hexdigest() == digest
        model.write_bytes(original)

    def run(binary, command, path, destination=None, extra=()):
        output = ([] if destination is None else
                  ["--v2", "--resolved-registry-uri", "resolved.yaml", "-o", destination])
        result = subprocess.run(
            [binary, "--quiet", "--config", config, "registry", command,
             "-r", path, "--diagnostic-format", "json", *extra, *output],
            cwd=work, capture_output=True, timeout=60, env={**os.environ, "NO_COLOR": "1"})
        assert not result.stdout, result
        return result

    def succeeded(result):
        assert result.returncode == 0 and not result.stderr, result

    def wire(folder):
        assert sorted(path.name for path in folder.iterdir()) == ["manifest.yaml", "resolved.yaml"]
        return {path.name: json.loads(subprocess.check_output([cue, "export", path], timeout=20))
                for path in folder.iterdir()}

    def refuse(result, text):
        assert result.returncode == 1 and text in result.stderr.decode(), result
        assert not (work / "refused").exists()

    for path in (source, source.name):
        succeeded(run(stock, "check", path))
        if native:
            succeeded(run(native, "check", path, extra=flags))
    if native:
        refuse(run(native, "check", source, extra=flat), "requires regular files")
        bad = run(native, "check", source, extra=("--cue-v1-recursive", "--skip-policies"))
        assert bad.returncode == 2 and b"--cue-v1-directory" in bad.stderr, bad

    manifest.write_text("file_format: definition_manifest/2.0\n"
                        "schema_url: https://example.test/recursive/1.0.0\n")
    expected = None
    for label, path in (("absolute", source), ("relative", source.name)):
        before = work / f"stock-{label}"
        succeeded(run(stock, "package", path, before))
        observed = wire(before)
        if expected is None:
            expected = observed
        assert observed == expected
        if native:
            after = work / f"native-{label}"
            succeeded(run(native, "package", path, after, flags))
            assert wire(after) == expected

    names = [a["key"] for a in expected["resolved.yaml"]["attribute_catalog"]]
    assert {"android.app.state", "android.state", "error.type"}.issubset(names)
    assert expected["manifest.yaml"]["stability"] == "development"
    assert all(hashlib.sha256((source / rel).read_bytes()).hexdigest() == digest
               for rel, digest in files.items())

    if native:
        refused = work / "refused"
        occupied = work / "native-relative"
        previous = {p.name: (p.read_bytes(), p.stat().st_ino, p.stat().st_mtime_ns) for p in occupied.iterdir()}

        refuse(run(native, "package", source, refused, flat), "requires regular files")
        refuse(run(native, "package", source, occupied, flags), "Failed to write output file")

        for relative, text in (
            ("android/manifest.yaml", "root manifest"),
            ("error/guard.rego", "policy files"),
            ("android/registry-policy.cue", "policy files"),
            ("error/notes.md", "unsupported recursive V1 directory entry"),
            ("android/registry_manifest.yaml", "does not accept legacy manifests"),
        ):
            guard = source / relative
            guard.touch()
            for output in (refused, occupied):
                refuse(run(native, "package", source, output, flags), text)
            guard.unlink()

        for relative, original in (
            ("one-link.yaml", source / "android/registry.yaml"),
            ("directory-link", source / "error"),
        ):
            link = source / relative
            link.symlink_to(original, target_is_directory=original.is_dir())
            refuse(run(native, "package", source, refused, flags), "symlinks")
            link.unlink()
        root_alias = work / "alias"
        root_alias.symlink_to(work, target_is_directory=True)
        refuse(run(native, "package", root_alias / source.name, refused, flags), "without symlinks")
        refuse(run(native, "package", f"{source.name}/android/..", refused, flags), "parent traversal")

        depth = source / "one/two/three/four"
        depth.mkdir(parents=True)
        refuse(run(native, "package", source, refused, flags), "levels")
        shutil.rmtree(source / "one")
        with tempfile.TemporaryDirectory(dir=work) as count_dir:
            count = Path(count_dir)
            for i in range(65):
                (count / f"definition-{i}.yaml").touch()
            refuse(run(native, "package", count, refused, flags), "at most 64 entries")
        with tempfile.TemporaryDirectory(dir=work) as count_dir:
            count = Path(count_dir)
            for i in range(33):
                (count / f"definition-{i}.yaml").touch()
            refuse(run(native, "package", count, refused, flags), "at most 32 authored definitions")
        with tempfile.TemporaryDirectory(dir=work) as count_dir:
            count = Path(count_dir)
            for i in range(17):
                (count / f"directory-{i}").mkdir()
            refuse(run(native, "package", count, refused, flags), "16 subdirectories")
        if hasattr(os, "mkfifo"):
            fifo = source / "stream.yaml"
            os.mkfifo(fifo)
            refuse(run(native, "package", source, refused, flags), "special files")
            fifo.unlink()
        assert previous == {p.name: (p.read_bytes(), p.stat().st_ino, p.stat().st_mtime_ns) for p in occupied.iterdir()}
    print("Recursive V1 directory: controlled relative paths and exact pristine Android+Error stock wire.")
PY
