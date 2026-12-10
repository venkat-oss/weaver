#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
export TERM=dumb NO_COLOR=1
exec python3 - <<'PY'
"""Stock CLI oracle for bundled GitHub workflow-command diagnostics.

The observed legacy behaviors here are not all desired native behaviors. In
particular, don't use a failing exit or an empty diagnostic stream as evidence
that a mutating command had no effects. Never run these against a real artifact.
"""
import json
import os
from pathlib import Path
import subprocess
import tempfile

stock = os.environ.get("WEAVER", "weaver")
legacy = os.environ.get("WEAVER_CLI", "target/debug/weaver")

with tempfile.TemporaryDirectory(prefix="weaver-diag-") as tmp:
    root = Path(tmp)
    config = root / "config.toml"
    config.write_text("", encoding="utf-8")
    source = root / "src"
    source.mkdir()
    (source / "manifest.yaml").write_text(
        "file_format: definition_manifest/2.0\n"
        "schema_url: https://example.test/diag/1.0.0\n"
        "stability: stable\n",
        encoding="utf-8",
    )
    (source / "model.yaml").write_bytes(
        Path("cue-native/testdata/events/model.yaml").read_bytes()
    )
    rego = root / "sample.rego"
    rego.write_text(
        'package after_resolution\n'
        'import rego.v1\n'
        'deny contains {"id": "qa_policy", '
        '"message": "token % and comma, with colon: observed", "level": "violation", '
        '"context": {"nested": {"x": 3}, "array": ["row", true]}}\n',
        encoding="utf-8",
    )
    template_root = root / "custom"
    gh = "gh_workflow_command"
    custom = template_root / gh
    custom.mkdir(parents=True)
    defaults = Path("defaults/diagnostic_templates") / gh
    (custom / "weaver.yaml").write_bytes((defaults / "weaver.yaml").read_bytes())
    custom_template = custom / "errors.txt.j2"

    def run(binpath, command, *options, format=gh, stdout=True, template=None, v2=True):
        template = template if template is not None else root / "no-overrides"
        return subprocess.run(
            [binpath, "--quiet", "--config", config, "registry", command,
             *(["--v2"] if v2 else []),
             "--diagnostic-format", format, "--diagnostic-template", template,
             f"--diagnostic-stdout={str(stdout).lower()}", *options],
            capture_output=True,
            timeout=20,
        )

    def compare(command, *options, status, **kwargs):
        reference = run(stock, command, *options, **kwargs)
        candidate = run(legacy, command, *options, **kwargs)
        assert (reference.returncode, reference.stdout, reference.stderr) == (
            candidate.returncode, candidate.stdout, candidate.stderr
        ), (reference, candidate)
        assert reference.returncode == status, reference
        return candidate

    missing = ["--skip-policies", "-r", root / "absent"]
    missing_gh = compare("check", *missing, status=1)
    assert missing_gh.stdout == b"\n::group::Diagnostic report\n\n::endgroup::\n\n"
    assert not missing_gh.stderr
    missing_to_stderr = compare("check", *missing, stdout=False, status=1)
    assert not missing_to_stderr.stdout and missing_to_stderr.stderr == missing_gh.stdout
    warned = compare("check", "-r", source, "--skip-policies", status=0)
    assert warned.stdout == missing_gh.stdout and not warned.stderr

    # Stock hides ordinary diagnostics in this format; the same failure has a
    # substantive message in JSON. An empty group is not proof of zero findings.
    missing_json = compare("check", *missing, format="json", status=1)
    assert str(root / "absent") in json.loads(missing_json.stdout)[0]["diagnostic"]["message"]

    policy = ["-r", source, "-p", rego]
    mixed = compare("check", *policy, status=1)
    annotation = (
        f"::error file={source}, title=qa_policy::message=token % and comma, "
        "with colon: observed"
    ).encode()
    assert annotation in mixed.stdout.splitlines()
    assert mixed.stdout.count(b"::group::") == mixed.stdout.count(b"::endgroup::") == 2
    assert b"Policy violation: id=qa_policy" in mixed.stdout
    assert b"requirement_level" not in mixed.stdout
    assert not mixed.stderr
    mixed_to_stderr = compare("check", *policy, stdout=False, status=1)
    assert not mixed_to_stderr.stdout and mixed_to_stderr.stderr == mixed.stdout

    # V1 permits a clean source with no warning, so test an isolated policy
    # annotation (and an entirely empty stream when policies are skipped).
    v1 = root / "v1-source"
    v1.mkdir()
    (v1 / "model.yaml").write_text(
        "groups:\n"
        "  - id: registry.example\n"
        "    type: attribute_group\n"
        "    brief: Example.\n"
        "    stability: stable\n"
        "    attributes:\n"
        "      - id: example.value\n"
        "        type: string\n"
        "        brief: Example attribute.\n"
        "        stability: stable\n"
        '        examples: ["demo"]\n'
    )
    clean = compare("check", "-r", v1, "--skip-policies", status=0, v2=False)
    assert not clean.stdout and not clean.stderr
    policy_only = compare("check", "-r", v1, "-p", rego, status=1, v2=False)
    assert policy_only.stdout == (
        b"\n::group::Policy violation report\n"
        + annotation.replace(str(source).encode(), str(v1).encode())
        + b"\n::endgroup::\n\n"
    )
    assert not policy_only.stderr
    mixed_json = compare("check", *policy, format="json", status=1)
    rows = json.loads(mixed_json.stdout)
    assert any(row["diagnostic"].get("severity") == "Warning" for row in rows)
    findings = [row["error"]["violation"] for row in rows
                if row["error"].get("type") == "policy_violation"]
    assert len(findings) == 1 and findings[0]["id"] == "qa_policy"
    assert findings[0]["context"] == {"nested": {"x": 3}, "array": ["row", True]}
    mixed_ansi = compare("check", *policy, format="ansi", status=1)
    assert b'{"x": 3}' in mixed_ansi.stdout and b'["row", true]' in mixed_ansi.stdout

    custom_template.write_text("CUSTOM github finding count: {{ ctx | length }}\n", encoding="utf-8")
    custom_rendered = compare("check", *missing, template=template_root, status=1)
    assert b"CUSTOM github finding count: 1" in custom_rendered.stdout
    assert b"::group::" not in custom_rendered.stdout

    # An invalid custom renderer can fail after legacy resolve has overwritten a
    # previous artifact. On this fixture resolve returns warnings; the broken
    # renderer still yields exit 1 and no rendered diagnostics under --quiet.
    # The restricted profile must preflight unsupported diagnostics BEFORE
    # effects rather than using this legacy result as its intended contract.
    custom_template.write_text("{{\n", encoding="utf-8")
    for binary in (stock, legacy):
        destination = root / "previous.json"
        sentinel = b"previously verified artifact\n"
        destination.write_bytes(sentinel)
        result = run(
            binary, "resolve", "-r", source, "--skip-policies", "--format", "json",
            "--output", destination, template=template_root,
        )
        assert result.returncode == 1 and not result.stdout and not result.stderr, result
        artifact = destination.read_bytes()
        assert artifact != sentinel
        assert json.loads(artifact)["schema_url"] == "https://example.test/diag/1.0.0"

    # Verify a non-mutating check with an available renderer still exposes
    # diagnostics, even without an explicit policy finding.
    assert compare("check", "-r", source, "--skip-policies", format="json",
                   status=0).stdout

print("Verified legacy GitHub annotations, JSON/ANSI mixed evidence, override priority, and post-write failure.")
PY
