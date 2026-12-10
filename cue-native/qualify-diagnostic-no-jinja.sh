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
stock = os.environ.get("WEAVER", "weaver")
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
    (redirect / "gh_workflow_command").mkdir()
    (redirect / "gh_workflow_command/errors.txt.j2").write_text("{{\n")
    conf = root / "config.toml"
    conf.write_text(
        '[diagnostics]\nformat = "gh_workflow_command"\n'
        f'template = {json.dumps(str(redirect))}\nstdout = true\n'
    )
    untouched = root / "existing.json"
    absent = root / "absent.json"
    sentinel = b"preserve this previous artifact\n"
    untouched.write_bytes(sentinel)

    def run(command, *args, renderer=binary):
        return subprocess.run(
            [renderer, "--quiet", "--config", conf, "registry", command,
             "--v2", "-r", source, *args], capture_output=True, timeout=25,
        )

    for destination in (untouched, absent):
        for override in ([], ["--diagnostic-format", "ansi"],
                         ["--diagnostic-format", "custom-format"]):
            result = run("resolve", "--skip-policies", "--format", "json",
                         "--output", destination, *override)
            assert result.returncode == 1 and not result.stdout, result
            assert b"unavailable without legacy-jinja support" in result.stderr, result
            assert untouched.read_bytes() == sentinel and not absent.exists()
    ok = run("resolve", "--skip-policies", "--format", "json", "--output", absent,
             "--diagnostic-format", "json")
    assert ok.returncode == 0, ok
    assert json.loads(absent.read_bytes())["schema_url"].endswith("/no-jinja-diag/1.0.0")

    # Built-in GitHub workflow commands work without Jinja. Compare streams,
    # including the legacy omission of ordinary diagnostic text.
    gh = ("--diagnostic-format", "gh_workflow_command",
          "--diagnostic-template", root / "no-overrides")
    ordinary = run("check", "--skip-policies", *gh, renderer=stock)
    observed = run("check", "--skip-policies", *gh)
    assert ordinary.returncode == observed.returncode == 0, (ordinary, observed)
    assert ordinary.stdout == observed.stdout == b"\n::group::Diagnostic report\n\n::endgroup::\n\n"
    assert not ordinary.stderr and not observed.stderr
    for renderer in (stock, binary):
        stderr = run("check", "--skip-policies", *gh, "--diagnostic-stdout=false",
                     renderer=renderer)
        assert stderr.returncode == 0 and not stderr.stdout, stderr
        assert stderr.stderr == ordinary.stdout

    rego = root / "scope.rego"
    rego.write_text(
        'package after_resolution\nimport rego.v1\n'
        'deny contains {"id":"complex","message":"test","level":"violation",'
        '"context":{"nested":{"id":3},"list":["a",true]}}\n'
    )
    args = ("-p", rego, "--diagnostic-format", "ansi",
            "--diagnostic-template", root / "no-overrides")
    expected = run("check", *args, renderer=stock)
    observed = run("check", *args)
    assert expected.returncode == observed.returncode == 1, (expected, observed)
    assert not expected.stderr and not observed.stderr, (expected, observed)
    assert observed.stdout == expected.stdout, (expected, observed)
    assert b'{"id": 3}' in observed.stdout and b'["a", true]' in observed.stdout

    # A scalar is not the stock ANSI template's iterable context. Preserve
    # evidence as JSON only for the unavailable legacy-renderer case.
    rego.write_text(
        'package after_resolution\nimport rego.v1\n'
        'deny contains {"id":"scalar","message":"test","level":"violation",'
        '"context":17}\n'
    )
    fallback = run("check", *args)
    assert fallback.returncode == 1 and not fallback.stderr, fallback
    rows = json.loads(fallback.stdout)
    violations = [row["error"]["violation"] for row in rows
                  if row["error"].get("type") == "policy_violation"]
    assert len(violations) == 1 and violations[0]["id"] == "scalar", violations
    assert violations[0]["context"] == 17

    expected = run("check", "-p", rego, *gh, renderer=stock)
    observed = run("check", "-p", rego, *gh)
    assert expected.returncode == observed.returncode == 1, (expected, observed)
    assert not expected.stderr and not observed.stderr
    assert expected.stdout == observed.stdout
    assert b"::group::Policy violation report" in observed.stdout
    assert b"context=17" in observed.stdout
    assert b"requirement_level" not in observed.stdout

print("No-Jinja diagnostics: custom renderer preflight; stock ANSI and workflow-command bytes; scalar evidence preserved.")
PY
