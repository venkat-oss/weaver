#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Requires Python 3 with jsonschema and CUE on PATH. Does not fetch reference schemas.
set -eu
cd "$(dirname "$0")/.."
: "${WEAVER_LEGACY_CLI:?provide the absolute default CLI path}"
: "${WEAVER_ENGINE_FREE_CLI:?provide the absolute all-off CLI path}"
export WEAVER_LEGACY_CLI WEAVER_ENGINE_FREE_CLI TERM=dumb NO_COLOR=1
exec python3 - <<'PY'
from copy import deepcopy
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile

from jsonschema.validators import validator_for
from referencing import Registry

legacy = Path(os.environ["WEAVER_LEGACY_CLI"]).resolve(strict=True)
restricted = Path(os.environ["WEAVER_ENGINE_FREE_CLI"]).resolve(strict=True)
assert not legacy.samefile(restricted), "supply distinct compiled artifacts"
kinds = (
    "resolved-registry", "semconv-group", "semconv-definition-v2",
    "resolved-registry-v2", "materialized-registry-v2", "diff", "diff-v2",
    "publication-manifest-v2", "definition-manifest-v2", "policy-finding",
    "weaver-config",
)

with tempfile.TemporaryDirectory(prefix="weaver-engine-free-schema-") as tmp:
    tmp = Path(tmp)
    config = tmp / "config.toml"
    config.write_text("")

    def run(binary, *args):
        return subprocess.run(
            [binary, "--quiet", "--config", config, "registry", *args],
            capture_output=True, timeout=30,
        )

    validators = {}
    for binary in (legacy, restricted):
        help_result = run(binary, "json-schema", "--help")
        assert help_result.returncode == 0, help_result
        offered = re.findall(rb"^          - ([-a-z0-9]+):", help_result.stdout, re.M)
        assert [kind.decode() for kind in offered] == list(kinds), offered

    for kind in kinds:
        args = ("json-schema", "--json-schema", kind)
        default = run(legacy, *args)
        actual = run(restricted, *args)
        assert default.returncode == actual.returncode == 0, (kind, default, actual)
        assert not default.stderr and not actual.stderr, (kind, default, actual)
        assert default.stdout and actual.stdout == default.stdout, kind
        schema = json.loads(actual.stdout)
        assert schema["$defs"], kind
        cls = validator_for(schema)
        cls.check_schema(schema)
        validators[kind] = cls(schema, registry=Registry())

        output = tmp / f"{kind}.json"
        written = run(restricted, *args, "--output", output)
        assert written.returncode == 0 and not written.stdout and not written.stderr, written
        assert json.loads(output.read_bytes()) == schema, kind
    implied = run(restricted, "json-schema")
    explicit = run(restricted, "json-schema", "--json-schema", "resolved-registry")
    assert implied.returncode == explicit.returncode == 0
    assert implied.stdout == explicit.stdout

    existing = tmp / "existing"
    absent = tmp / "absent"
    sentinel = b"leave existing schema unchanged\n"
    existing.write_bytes(sentinel)
    for output in (existing, absent):
        refused = run(restricted, "json-schema", "--json-schema", "bogus-type", "--output", output)
        assert refused.returncode == 2 and not refused.stdout, refused
        assert b"invalid value" in refused.stderr, refused
        assert existing.read_bytes() == sentinel and not absent.exists()

    model = Path("cue-native/testdata/package-policy")
    registry = ("--v2", "--cue-file", model / "registry.cue")
    inputs = (*registry, "--cue-file", "cue-native/testdata/package/publication.cue")
    artifacts = tmp / "package"
    package = run(restricted, "package", *inputs, "--skip-policies",
                  "--resolved-registry-uri", "resolved.yaml", "--output", artifacts)
    assert package.returncode == 0, package
    assert sorted(p.name for p in artifacts.iterdir()) == ["manifest.yaml", "resolved.yaml"]

    def from_yaml(path):
        return json.loads(subprocess.check_output(["cue", "export", path], timeout=25))

    resolved = from_yaml(artifacts / "resolved.yaml")
    manifest = from_yaml(artifacts / "manifest.yaml")
    browse = run(restricted, "resolve", *inputs, "--skip-policies", "--format", "json")
    assert browse.returncode == 0, browse
    materialized = json.loads(browse.stdout)
    for artifact in (resolved, manifest, materialized):
        assert artifact["schema_url"] == "https://test.example/schemas/1.0.0"

    def verify(kind, original, key):
        validator = validators[kind]
        validator.validate(original)
        altered = deepcopy(original)
        altered[key] = {"must_be_rejected": True}
        errors = list(validator.iter_errors(altered))
        assert any(list(error.path) == [key] for error in errors), (kind, key, errors)

    verify("publication-manifest-v2", manifest, "resolved_registry_uri")
    verify("resolved-registry-v2", resolved, "attribute_catalog")
    verify("materialized-registry-v2", materialized, "schema_url")

    findings = run(restricted, "check", *registry, "--cue-file", model / "violations.cue",
                   "--cue-policy-file", model / "policy.cue", "--diagnostic-format", "json")
    assert findings.returncode == 1 and not findings.stdout, findings
    rows = [row["error"]["violation"] for row in json.loads(findings.stderr)
            if row["error"].get("type") == "policy_violation"]
    assert len(rows) == 2, rows
    assert {r["id"] for r in rows} == {"forbidden_required_metric_attribute"}, rows
    assert {r["signal_name"] for r in rows} == {
        "demo.backend.duration", "demo.frontend.duration",
    }, rows
    for row in rows:
        # The diagnostic adapter adds its own discriminator; the advertised
        # standalone PolicyFinding schema describes the inner finding only.
        assert row["type"] == "PolicyFinding", row
        diagnostic_errors = list(validators["policy-finding"].iter_errors(row))
        assert len(diagnostic_errors) == 1 and diagnostic_errors[0].validator == "additionalProperties"
        finding = {key: value for key, value in row.items() if key != "type"}
        verify("policy-finding", finding, "level")

print("All-off JSON Schema: 11 exact schemas, file/stdout and parse controls, actual CUE package/resolve/policy contracts.")
PY
