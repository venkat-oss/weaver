#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
: "${WEAVER_NO_JINJA_CLI:?provide the absolute compiled no-Jinja CLI path}"
export TERM=dumb NO_COLOR=1
exec python3 - <<'PY'
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

stock = Path(shutil.which(os.environ.get("WEAVER", "weaver"))).resolve(strict=True)
candidate = Path(os.environ["WEAVER_NO_JINJA_CLI"]).resolve(strict=True)
assert not stock.samefile(candidate)
with stock.open("rb") as f:
    assert hashlib.file_digest(f, "sha256").hexdigest() == "480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba"

with tempfile.TemporaryDirectory(prefix="weaver-mixed-case-diag-") as tmp:
    root = Path(tmp)
    conf = root / "config.toml"
    conf.write_text('[diagnostics]\nformat = "JSON"\nstdout = true\n')
    absent = root / "absent-registry"
    valid = root / "valid"
    valid.mkdir()
    (valid / "manifest.yaml").write_text(
        "file_format: definition_manifest/2.0\n"
        "schema_url: https://example.test/diagnostics/1.0.0\nstability: stable\n")
    (valid / "model.yaml").write_bytes(Path("cue-native/testdata/events/model.yaml").read_bytes())
    overrides = root / "diagnostic_templates"
    overrides.mkdir()

    def run(binary, command, source, *args):
        return subprocess.run(
            [binary, "--quiet", "--config", conf, "registry", command, "--v2",
             "-r", source, "--skip-policies", *args], cwd=root,
            capture_output=True, timeout=20)

    # Use one exact spelling selected by TOML, and two by CLI override.
    results = {}
    for spelling, fmt in (("JSON", ()), ("JsOn", ("--diagnostic-format", "JsOn")),
                          ("json", ("--diagnostic-format", "json"))):
        for use_stdout in (True, False):
            flags = (*fmt, f"--diagnostic-stdout={str(use_stdout).lower()}")
            expected = run(stock, "check", absent, *flags)
            actual = run(candidate, "check", absent, *flags)
            assert (actual.returncode, actual.stdout, actual.stderr) == (
                expected.returncode, expected.stdout, expected.stderr), (expected, actual)
            assert actual.returncode == 1 and not (actual.stderr if use_stdout else actual.stdout)
            selected = actual.stdout if use_stdout else actual.stderr
            assert str(absent) in selected.decode()
            [row] = json.loads(selected)
            assert list(row) == (
                ["diagnostic", "error"] if spelling == "json" else ["error", "diagnostic"]
            ), row
            results[spelling] = selected
    assert results["JSON"] == results["JsOn"] != results["json"]
    assert json.loads(results["JSON"]) == json.loads(results["json"])

    # A lower-case override cannot intercept the upper-case built-in.
    (overrides / "json").touch()
    expected = run(stock, "check", absent)
    actual = run(candidate, "check", absent)
    assert (actual.returncode, actual.stdout, actual.stderr) == (1, expected.stdout, b"")
    assert actual.stdout == results["JSON"]

    # Exact ambient override objects, including dangling symlinks and
    # malformed targets, must still prevent the command's filesystem effects.
    existing = root / "existing.json"
    existing.write_bytes(b"preserve previous artifact\n")
    previous = existing.stat()
    fresh = root / "fresh.json"
    target = overrides / "JSON"
    for kind in ("symlink", "file", "custom"):
        if kind == "symlink":
            target.symlink_to(root / "absent-target")
        elif kind == "file":
            target.touch()
        else:
            target.mkdir()
            (target / "weaver.yaml").write_text(
                "templates:\n  - template: marker.txt.j2\n    filter: .\n    application_mode: single\n")
            (target / "marker.txt.j2").write_text("CUSTOM UPPERCASE DIAGNOSTIC\n")
            legacy = run(stock, "check", absent)
            assert legacy.returncode == 1 and legacy.stdout == b"CUSTOM UPPERCASE DIAGNOSTIC\n"
        for output in (existing, fresh):
            refused = run(candidate, "resolve", valid, "--format", "json", "--output", output)
            assert refused.returncode == 1 and not refused.stdout, refused
            assert b"Diagnostic template override" in refused.stderr, refused
            assert not fresh.exists()
            assert existing.read_bytes() == b"preserve previous artifact\n"
            assert (existing.stat().st_ino, existing.stat().st_mtime_ns) == (
                previous.st_ino, previous.st_mtime_ns)
        if kind != "custom":
            target.unlink()

    # CLI template root must override the matching ambient template root.
    clean = root / "no-overrides"
    clean.mkdir()
    ok = run(candidate, "resolve", valid, "--format", "json", "--output", fresh,
             "--diagnostic-template", clean)
    assert ok.returncode == 0, ok
    assert json.loads(fresh.read_bytes())["schema_url"].endswith("/diagnostics/1.0.0")

print("Stock mixed-case JSON diagnostics are exact; ambient overrides refuse before effects.")
PY
