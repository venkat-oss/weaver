#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
exec python3 - "${1:-}" <<'PY'
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

mode = sys.argv[1]
assert mode in ("", "--engine-free", "--direct")
stock = Path(shutil.which(os.environ.get("WEAVER", "weaver"))).resolve()
native = Path(os.environ["WEAVER_CLI"]).resolve()
cue = os.environ.get("CUE", "cue")
assert subprocess.check_output([stock, "--version"]) == b"weaver 0.29.0\n"
module = Path.cwd() / "cue-native"
owner = "https://example.test/metadata/1.0.0"
env = {**os.environ, "NO_COLOR": "1"}
fmt = "definition_manifest/2.0"

with tempfile.TemporaryDirectory(prefix="weaver-manifest-metadata-") as directory:
    root = Path(directory)
    source = root / "model"
    source.mkdir()
    manifest = source / "manifest.yaml"
    config = root / "empty.toml"
    config.touch()
    definitions = source / "a definitions.yml"
    definitions.write_text('''file_format: definition/2
metrics:
  - name: demo.counter
    brief: A counter.
    instrument: counter
    stability: stable
    unit: "{count}"
    requirement_level: recommended
''')

    def call(binary, command, output=None):
        args = [binary, "--quiet", "--config", config, "registry", command, "-r", source,
                "--v2", "--diagnostic-format", "json"]
        if output is not None:
            args += ["--resolved-registry-uri", "resolved.yaml", "-o", output]
        result = subprocess.run(args, cwd=root, env=env, capture_output=True, timeout=30)
        assert not result.stdout, result
        return result

    def wire(out):
        assert sorted(p.name for p in out.iterdir()) == ["manifest.yaml", "resolved.yaml"]
        return {p.name: json.loads(subprocess.check_output([cue, "export", p], timeout=15))
                for p in out.iterdir()}

    def direct_case(label):
        stage = root / f"{label}-stage"
        stage.mkdir()
        staged_source = stage / "model.cue"
        staged_manifest = stage / "manifest.cue"
        for path, out, labels in (
            (definitions, staged_source, ["-l", "_directoryDefinitions:", "-l", json.dumps(definitions.name) + ":"]),
            (manifest, staged_manifest, ["-l", "_directoryManifests:"]),
        ):
            subprocess.run([cue, "import", "-p", "registry", "--list", *labels,
                            "yaml:", path, "-o", out], check=True, timeout=15)
        inputs = [module / f"{name}.cue" for name in (
            "registry", "materialized", "import-v2", "directory-check",
            "directory-manifest", "directory-publication", "package")] + [staged_source, staged_manifest]
        policy = "(#DirectoryManifestFormat & {documents: _directoryManifests}).needs_format_warning"
        witness = json.loads(subprocess.check_output([cue, "export", *inputs, "-e", policy], timeout=15))
        raw = json.loads(subprocess.check_output([cue, "export", *inputs,
                                                  "-e", "_directoryManifests[0]"], timeout=15))
        decoded = json.loads(subprocess.check_output([cue, "export", *inputs,
                                                      "-e", "publicationWire"], timeout=15))
        dest = root / f"{label}-direct"
        dest.mkdir()
        for filename, yaml in decoded.items():
            (dest / f"{filename}.yaml").write_text(yaml)
        return witness, raw, wire(dest)

    for label, format_line, maturity, desc_line, expected_maturity, needs_warning in (
        ("stable-empty", f"file_format: {fmt}\n", "stable", 'description: ""\n', "stable", False),
        ("development-absent", f"file_format: {fmt}\n", "development", "", "development", False),
        ("rc-null", f"file_format: {fmt}\n", "release_candidate", "description: null\n", "release_candidate", False),
        ("experimental-nonempty", f"file_format: {fmt}\n", "experimental", "description: Markdown.\n", "development", False),
        ("legacy-absent", "", "release_candidate", "", "release_candidate", True),
        ("legacy-null", "file_format: null\n", "experimental", "description: null\n", "development", True),
    ):
        manifest.write_text(format_line + f"schema_url: {owner}\nstability: {maturity}\n" + desc_line)
        original_bytes = manifest.read_bytes()
        old, current = root / f"{label}-stock", root / f"{label}-cue"
        expected_package = call(stock, "package", old)
        expected_check = call(stock, "check")
        assert expected_package.returncode == expected_check.returncode == 0, (expected_package, expected_check)
        package_warnings = json.loads(expected_package.stderr)
        errors = [x["error"] for x in package_warnings]
        assert errors == [x["error"] for x in json.loads(expected_check.stderr)]
        assert len(errors) == 1 + needs_warning
        if needs_warning:
            assert errors[0] == {"MissingManifestFileFormat": {
                "path": str(manifest), "expected_format": fmt}}
        assert errors[-1] == {"FailToResolveDefinition": {"UnstableFileFormat": {
            "file_format": "definition/2", "provenance": str(definitions)}}}

        if mode == "--direct":
            witness, raw, result = direct_case(label)
            assert witness == needs_warning
            assert ("file_format" in raw) == bool(format_line)
            assert ("description" in raw) == bool(desc_line)
            if "null" in desc_line:
                assert raw["description"] is None
            assert raw["stability"] == maturity
        else:
            actual_package = call(native, "package", current)
            actual_check = call(native, "check")
            assert actual_package.returncode == actual_check.returncode == 0, (actual_package, actual_check)
            def comparable_warnings(records, *, stock_output=False):
                if not needs_warning:
                    return records
                # The old formatter can reflow this long manifest warning.
                # Keep the warning glyph and every non-layout character.
                first, unstable = records
                first_ansi = first["diagnostic"]["ansi_message"]
                first["diagnostic"]["ansi_message"] = "".join(
                    first_ansi.replace("\n  │", "").split()
                )
                assert first["diagnostic"]["severity"] == "Warning"
                # Stock may omit the JSON severity of the following already
                # rendered unstable-definition warning in this mixed report.
                # The new renderer always marks it explicitly as a warning.
                if stock_output and "severity" not in unstable["diagnostic"]:
                    assert "⚠" in unstable["diagnostic"]["ansi_message"]
                    unstable["diagnostic"]["severity"] = "Warning"
                assert unstable["diagnostic"]["severity"] == "Warning"
                return records

            got_package = comparable_warnings(json.loads(actual_package.stderr))
            want_package = comparable_warnings(package_warnings, stock_output=True)
            assert got_package == want_package, (label, got_package, want_package)
            got_check = comparable_warnings(json.loads(actual_check.stderr))
            want_check = comparable_warnings(json.loads(expected_check.stderr), stock_output=True)
            assert got_check == want_check, (label, got_check, want_check)
            result = wire(current)

        assert result == wire(old), result
        published = result["manifest.yaml"]
        assert published["stability"] == expected_maturity
        assert ("description" in published) == (bool(desc_line) and "null" not in desc_line)
        if '""' in desc_line:
            assert published["description"] == ""
        assert manifest.read_bytes() == original_bytes

    if mode == "--engine-free":
        occupied = root / "legacy-null-cue"
        cached = {p.name: (p.read_bytes(), p.stat().st_mtime_ns, p.stat().st_ino) for p in occupied.iterdir()}
        for bad in ('""', "not-supported", "manifest/2.0"):
            manifest.write_text(f"file_format: {bad}\nschema_url: {owner}\n")
            missing = root / "refused"
            for output in (missing, occupied):
                result = call(native, "package", output)
                assert result.returncode == 1 and b"file_format" in result.stderr, result
                assert b"MissingManifestFileFormat" not in result.stderr
            assert not missing.exists()
        assert cached == {p.name: (p.read_bytes(), p.stat().st_mtime_ns, p.stat().st_ino) for p in occupied.iterdir()}
    print("Local manifest metadata: exact typed stock warnings and authored/wire optionality.")
PY
