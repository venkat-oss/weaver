#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
exec python3 - <<'PY'
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

root = Path.cwd()
stock = Path(shutil.which(os.environ.get("WEAVER", "weaver"))).resolve()
native = Path(os.environ["WEAVER_CLI"]).resolve()
fixture = Path(os.environ["WEAVER_SEMCONV_V140"]).resolve()
pin = "7fe537301d17919af7d7eb65b32e9be35da2c497"
assert subprocess.check_output([stock, "--version"]) == b"weaver 0.29.0\n"

with tempfile.TemporaryDirectory(prefix="weaver-v1-local-check-") as scratch:
    work = Path(scratch)
    source = work / "authored"
    source.mkdir()
    config = work / "empty.toml"
    config.touch()

    def run(bin, location, *flags):
        return subprocess.run(
            [bin, "--quiet", "--config", config, "registry", "check", "-r", location,
             "--diagnostic-format", "json", *flags], cwd=work, capture_output=True,
            timeout=60, env={**os.environ, "NO_COLOR": "1"})

    def failed(result, reason):
        assert result.returncode == 1 and not result.stdout, result
        assert any(reason in row["diagnostic"]["message"]
                   for row in json.loads(result.stderr)), result

    for name, hash_, basename in (
        ("registry", "842ee3d5dbf955af75692ff0d92eb2141d75dde3cb69d457fb05a894a9a321c9", "z attributes.yaml"),
        ("metrics", "ca7fc129df8699d7737117465d4289d8b764ce58c67b2ddff384b2b1f7fc3aa1", "a metrics.yml"),
    ):
        content = subprocess.check_output(["git", "-C", fixture, "show", f"{pin}:model/signalr/{name}.yaml"])
        assert hashlib.sha256(content).hexdigest() == hash_
        (source / basename).write_bytes(content)

    flags = ("--cue-v1-directory", "--skip-policies")
    staged = {f.name: f.read_bytes() for f in source.iterdir()}
    assert (expected := run(stock, source)).returncode == 0, expected
    assert (actual := run(native, source, *flags)).returncode == 0, actual
    assert actual.stdout == expected.stdout == actual.stderr == expected.stderr == b""
    assert (explicit_v1 := run(native, source, *flags, "--v2=false")).returncode == 0, explicit_v1
    failed(run(native, source, *flags, "--v2=true"), "registry, resolution, or policy options")
    assert staged == {f.name: f.read_bytes() for f in source.iterdir()}
    failed(run(native, source, "--cue-v1-directory"), "requires policy skipping")
    failed(run(native, source, *flags, "--follow-symlinks"), "registry, resolution, or policy options")

    # Preserve the ordinary V1 path when CUE cannot represent the source.
    prefix = root / "crates/weaver_resolver/data/registry-test-10-prefix-refs/registry"
    for bin in (stock, native):
        assert (legacy := run(bin, prefix, "--skip-policies")).returncode == 0, legacy
    failed(run(native, prefix, *flags), "experimental")

    # Both authored and canonical checks remain effective across files.
    attrs = source / "z attributes.yaml"
    attrs.unlink()
    failed(run(native, source, *flags), "signalr.connection.status")
    attrs.write_bytes(staged[attrs.name])
    unexpected = source / "v2.yml"
    unexpected.write_bytes(b"file_format: definition/2\n")
    failed(run(native, source, *flags), "legacy_directory_format")
    unexpected.unlink()
    alias = source / "alias.yaml"
    alias.symlink_to(attrs)
    failed(run(native, source, *flags), "requires regular files")
    alias.unlink()
    attrs.write_bytes(staged[attrs.name] + b"\n---\n" + staged[attrs.name])
    failed(run(native, source, *flags), "multiple YAML documents")
    attrs.write_bytes(staged[attrs.name])
    (source / "registry-policy.cue").write_text("package registry\n")
    failed(run(native, source, *flags), "manifest or policy sidecar")
    print("Scoped native V1 local check: authentic multi-file source, retained legacy path, and strict refusals.")
PY
