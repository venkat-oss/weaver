#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
export NO_COLOR=1 TERM=dumb
exec python3 - "$@" <<'PY'
"""Verify the diagnostic template asset boundary on actual Weaver binaries."""
import json
import mmap
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

mode = sys.argv[1:]
assert mode in ([], ["--stock-only"], ["--engine-free"]), mode
defaults = Path("defaults/diagnostic_templates")
def snapshot(path):
    if not path.exists():
        return {}
    return {entry.relative_to(path).as_posix(): entry.read_bytes()
            for entry in path.rglob("*") if entry.is_file()}

expected = snapshot(defaults)
assert set(expected) == {
    "ansi/errors.txt.j2", "ansi/weaver.yaml",
    "gh_workflow_command/errors.txt.j2", "gh_workflow_command/weaver.yaml",
    "json/errors.json.j2", "json/weaver.yaml",
}
marker = b'::error file={{ item.error.provenance }}, title={{ item.error.violation.id }}'

def executable(name, fallback):
    command = os.environ.get(name, fallback)
    found = shutil.which(command)
    assert found, (name, command)
    return Path(found).resolve()

def contains_legacy_asset(binary):
    with binary.open("rb") as stream:
        with mmap.mmap(stream.fileno(), 0, access=mmap.ACCESS_READ) as mapped:
            return mapped.find(marker) != -1

stock = executable("WEAVER", "weaver")
assert subprocess.check_output([stock, "--version"], text=True).strip() == "weaver 0.29.0"
if mode == ["--engine-free"]:
    candidate = executable("WEAVER_ENGINE_FREE_CLI", "")
elif not mode:
    candidate = executable("WEAVER_CLI", "target/debug/weaver")

with tempfile.TemporaryDirectory(prefix="weaver-diagnostic-init-") as path:
    root = Path(path)
    config = root / "empty.toml"
    config.write_text("# Isolated diagnostic fixture.\n")
    reference = root / "output"

    def run(binary, *args):
        return subprocess.run(
            [binary, "--quiet", "--config", config, "diagnostic", "init", *args],
            cwd=root, capture_output=True, timeout=20,
        )

    def check_legacy(binary):
        assert contains_legacy_asset(binary), binary
        for selection in ("all", "ansi", "json", "gh_workflow_command", "does-not-exist"):
            destination = reference / selection
            assert not destination.exists()
            chosen = [] if selection == "all" else [selection]
            result = run(binary, "-t", destination, *chosen)
            assert (result.returncode, result.stdout, result.stderr) == (0, b"", b""), result
            selected = {key: value for key, value in expected.items()
                        if selection == "all" or key.startswith(selection + "/")}
            assert destination.exists() == bool(selected)
            assert snapshot(destination) == selected
            if selected:
                # Legacy intentionally refreshes bundled files, but never
                # drops an unrelated user file when asked to extract again.
                first = next(iter(selected))
                (destination / first).write_bytes(b"old bundled bytes")
                (destination / "user.txt").write_bytes(b"user sentinel")
                result = run(binary, "-t", destination, *chosen)
                assert (result.returncode, result.stdout, result.stderr) == (0, b"", b""), result
                assert snapshot(destination) == {**selected, "user.txt": b"user sentinel"}
        shutil.rmtree(reference)

    check_legacy(stock)
    if not mode:
        check_legacy(candidate)
    if mode == ["--engine-free"]:
        assert not contains_legacy_asset(candidate)
        previous = root / "saved"
        (previous / "ansi").mkdir(parents=True)
        content = b"preserve this existing asset\n"
        (previous / "ansi/errors.txt.j2").write_bytes(content)
        absent = root / "missing/child"
        for path in (previous, absent):
            for target in ([], ["json"], ["does-not-exist"]):
                res = run(candidate, "-t", path, "--diagnostic-format", "json",
                          "--diagnostic-stdout=false", *target)
                assert res.returncode == 1 and not res.stdout, res
                rows = json.loads(res.stderr)
                assert len(rows) == 1, rows
                assert "Diagnostic templates are unavailable without legacy-jinja support" in rows[0]["diagnostic"]["message"], rows
                assert snapshot(previous) == {"ansi/errors.txt.j2": content}
                assert not absent.parent.exists()
        res = run(candidate, "-t", absent, "--diagnostic-format", "gh_workflow_command")
        assert res.returncode == 1 and not res.stdout, res
        assert res.stderr == b"\n::group::Diagnostic report\n\n::endgroup::\n\n", res
        assert not absent.parent.exists()
        res = run(candidate, "-t", absent, "--diagnostic-format", "custom-format")
        assert res.returncode == 1 and not res.stdout, res
        assert b"unavailable without legacy-jinja support" in res.stderr, res
        assert not absent.parent.exists()
print("Diagnostic init: pinned stock asset bytes and selected extraction;"
      " restricted binary refuses without writes." if mode == ["--engine-free"]
      else "Diagnostic init: pinned stock asset bytes and selected extraction verified.")
PY
