#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
export TERM=dumb NO_COLOR=1
python3 - "$@" <<'PY'
"""Prove which live-check rendering paths and assets are present in real builds."""
import json
import mmap
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

mode = sys.argv[1:]
assert mode in ([], ["--stock-only"]), mode
repo = Path.cwd()
fixture = repo / "cue-native/testdata/live-check-oracle"
assets = [path.read_bytes() for path in sorted((repo / "defaults/live_check_templates").rglob("*"))
          if path.is_file()]
assert len(assets) == 3 and all(assets)


def binary(name, fallback=None):
    value = os.environ.get(name, fallback)
    result = value and shutil.which(value)
    return Path(result).resolve(strict=True) if result else None


def check_assets(path, embedded):
    with path.open("rb") as stream, mmap.mmap(stream.fileno(), 0, access=mmap.ACCESS_READ) as payload:
        assert [payload.find(asset) >= 0 for asset in assets] == [embedded] * len(assets), path


stock = binary("WEAVER", "weaver")
assert stock and subprocess.check_output([stock, "--version"]).strip() == b"weaver 0.29.0"
check_assets(stock, True)
if not mode:
    default = binary("WEAVER_LEGACY_CLI")
    restricted = binary("WEAVER_ENGINE_FREE_CLI")
    no_jinja_rego = binary("WEAVER_NO_JINJA_WITH_REGO_CLI")
    assert default and restricted and not default.samefile(restricted)
    check_assets(default, True)
    check_assets(restricted, False)
    if no_jinja_rego:
        check_assets(no_jinja_rego, False)

with tempfile.TemporaryDirectory(prefix="weaver-engine-free-live-check-") as workspace:
    root = Path(workspace)
    home = root / "home"
    home.mkdir()
    config = root / "weaver.toml"
    config.write_text((fixture / "matcher.toml").read_text())
    samples = root / "samples.json"
    samples.write_text((fixture / "samples.json").read_text().replace(',"type":"demo.checkout"', ""))
    advice = root / "noop.rego"
    advice.write_text("package live_check_advice\nimport rego.v1\ndeny contains {} if false\n")
    templates = root / "custom"
    custom_json = templates / "json"
    custom_json.mkdir(parents=True)
    (custom_json / "weaver.yaml").write_text(
        "templates:\n  - template: report.j2\n    filter: .\n    application_mode: single\n"
    )
    (custom_json / "report.j2").write_text("live-template-witness\n")
    configured = root / "configured.toml"
    configured.write_text(config.read_text() + f'\n[live-check]\ntemplates = {json.dumps(str(templates))}\n')
    env = {**os.environ, "HOME": str(home), "XDG_CACHE_HOME": str(home / ".cache")}
    source = ("-r", fixture / "registry", "--input-source", samples,
              "--input-format", "json", "--advice-policies", advice)

    def run(path, *args, settings=config):
        return subprocess.run(
            [path, "--quiet", "--config", settings, "registry", "live-check",
             "--v2", "--skip-policies", "--diagnostic-format", "json", *args],
            cwd=root, env=env, capture_output=True, timeout=20,
        )

    def reject(result, reason):
        assert result.returncode == 1 and not result.stdout, result
        assert reason in result.stderr, result

    def normalized_report(result):
        assert result.returncode == 1 and result.stdout, result
        data = result.stdout.decode().lstrip()
        decoder = json.JSONDecoder()
        records = []
        while data:
            record, end = decoder.raw_decode(data)
            records.append(record)
            data = data[end:].lstrip()
        return records

    def template_report(path, *args):
        result = run(path, *source, *args)
        assert result.returncode == 1 and result.stdout, result
        return result.stdout

    ansi = template_report(stock, "--format", "ansi")
    custom = template_report(stock, "--format", "json", "--templates", templates)
    assert b"live-template-witness" in custom and b"live-template-witness" not in ansi
    report = normalized_report(run(stock, *source, "--format", "json"))
    assert len(report) > 1
    if not mode:
        assert template_report(default, "--format", "ansi") == ansi
        assert template_report(default, "--format", "json", "--templates", templates) == custom
        assert normalized_report(run(default, *source, "--format", "json")) == report
        absent_source = ("-r", root / "missing-registry", "--input-source", "otlp")
        for label, binary_path in [("all-off", restricted), ("no-jinja", no_jinja_rego)]:
            if not binary_path:
                continue
            for format_name, flags, effective in [
                ("ansi", (), config),
                ("json", ("--templates", templates), config),
                ("json", (), configured),
            ]:
                directory = root / f"{label}-out"
                sentinel = directory / "sentinel"
                for prior in (False, True):
                    if prior:
                        directory.mkdir()
                        sentinel.write_bytes(b"keep report")
                    result = run(binary_path, *absent_source, "--format", format_name,
                                 "--output", directory, *flags, settings=effective)
                    reject(result, b"Jinja templates are unavailable" if no_jinja_rego == binary_path
                           else b"Legacy live-check advice requires the legacy-rego build feature")
                    if prior:
                        assert list(directory.iterdir()) == [sentinel] and sentinel.read_bytes() == b"keep report"
                        sentinel.unlink()
                        directory.rmdir()
                    else:
                        assert not directory.exists()
        if no_jinja_rego:
            assert normalized_report(run(no_jinja_rego, *source, "--format", "json")) == report

print("Live-check asset boundary: ANSI and local JSON template override retained only with Jinja.")
PY
if [ "${1:-}" != --stock-only ]; then
    WEAVER_CLI="$WEAVER_ENGINE_FREE_CLI" cue-native/test-live-check-cli.sh
fi
