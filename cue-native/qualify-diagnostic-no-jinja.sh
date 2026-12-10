#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
: "${WEAVER_NO_JINJA_CLI:?provide the absolute compiled no-Jinja CLI path}"
export TERM=dumb NO_COLOR=1
exec python3 - <<'PY'
import json
import os
from pathlib import Path
import subprocess
import tempfile

binary = os.environ["WEAVER_NO_JINJA_CLI"]
with tempfile.TemporaryDirectory(prefix="weaver-no-jinja-diag-") as tmp:
    root = Path(tmp)
    source = root / "source"
    source.mkdir()
    (source / "manifest.yaml").write_text(
        "file_format: definition_manifest/2.0\n"
        "schema_url: https://example.test/no-jinja-diag/1.0.0\n"
        "stability: stable\n"
    )
    (source / "model.yaml").write_bytes(Path("cue-native/testdata/events/model.yaml").read_bytes())
    redirect = root / "templates"
    (redirect / "ansi").mkdir(parents=True)
    (redirect / "ansi/errors.txt.j2").write_text("{{\n")
    conf = root / "config.toml"
    conf.write_text(
        '[diagnostics]\nformat = "gh_workflow_command"\n'
        f'template = {json.dumps(str(redirect))}\nstdout = true\n'
    )
    untouched = root / "existing.json"
    absent = root / "absent.json"
    sentinel = b"preserve this previous artifact\n"
    untouched.write_bytes(sentinel)

    def run(command, *args):
        return subprocess.run(
            [binary, "--quiet", "--config", conf, "registry", command,
             "--v2", "-r", source, *args], capture_output=True, timeout=25,
        )

    for destination in (untouched, absent):
        for override in ([], ["--diagnostic-format", "ansi"]):
            result = run("resolve", "--skip-policies", "--format", "json",
                         "--output", destination, *override)
            assert result.returncode == 1 and not result.stdout, result
            assert b"unavailable without legacy-jinja support" in result.stderr, result
            assert untouched.read_bytes() == sentinel and not absent.exists()
    ok = run("resolve", "--skip-policies", "--format", "json", "--output", absent,
             "--diagnostic-format", "json")
    assert ok.returncode == 0, ok
    assert json.loads(absent.read_bytes())["schema_url"].endswith("/no-jinja-diag/1.0.0")

    rego = root / "scope.rego"
    rego.write_text(
        'package after_resolution\nimport rego.v1\n'
        'deny contains {"id":"complex","message":"test","level":"violation",'
        '"context":{"nested":{"id":3},"list":["a",true]}}\n'
    )
    fallback = run("check", "-p", rego, "--diagnostic-format", "ansi",
                   "--diagnostic-template", root / "no-overrides")
    assert fallback.returncode == 1 and not fallback.stderr, fallback
    rows = json.loads(fallback.stdout)
    violations = [row["error"]["violation"] for row in rows
                  if row["error"].get("type") == "policy_violation"]
    assert len(violations) == 1 and violations[0]["id"] == "complex", violations
    assert violations[0]["context"] == {"nested": {"id": 3}, "list": ["a", True]}

print("No-Jinja diagnostics: invalid effective renderer refused before writes; nested findings preserved.")
PY
