#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
exec python3 - "${WEAVER:-weaver}" "${WEAVER_CLI:-target/debug/weaver}" "${1:-}" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

stock, candidate, mode = sys.argv[1:]
assert mode in ("", "--cue-only"), mode
fixture = Path("tests/v2_check_before_resolution")
source = (fixture / "test.yaml").read_bytes()
rego = (fixture / "before_resolution_error.rego").read_bytes()
assert hashlib.sha256(source).hexdigest() == "dd10eace08cc7ae4cefa6e675300bcaca249b0025a42a6417b89f10f059a0748"
assert hashlib.sha256(rego).hexdigest() == "0e6ffd502eb3c003a4badd34dc8b3c2ac7a5f2699f14aed92aadeefa919c32fb"
assert subprocess.check_output([stock, "--version"]) == b"weaver 0.29.0\n"
prefix, sep, span = source.partition(b"spans:\n")
assert sep and span.count(b"      - ref: my.attr\n") == 1
explicit = prefix + sep + span.replace(b"      - ref: my.attr\n",
                                       b"      - ref: my.attr\n        requirement_level: recommended\n")
rule_id = "missing_explicit_span_attribute_requirement"

with tempfile.TemporaryDirectory(prefix="weaver-span-authoring-") as path:
    root = Path(path)
    config = root / "empty.toml"
    config.touch()
    folder = root / "model"
    folder.mkdir()
    model = folder / "model.yaml"
    model.write_bytes(source)
    legacy = folder / "before_resolution_error.rego"
    legacy.write_bytes(rego)
    policy = root / "policy.cue"
    policy.write_text('package registry\nbeforeResolutionPolicy: explicit_span_attribute_requirements: "my.span": true\n')
    env = {**os.environ, "NO_COLOR": "1"}

    def run(*argv):
        return subprocess.run(argv, env=env, capture_output=True, timeout=60)

    def command(binary, operation, *options):
        return run(binary, "--quiet", "--config", config, "registry", operation,
                   "-r", folder, "--v2", "--diagnostic-format", "json", *options)

    # Establish the stock boundary with the exact original inputs: the custom
    # before-resolution Rego policy is recognized but does not run in V2.
    legacy_warning = command(stock, "check")
    assert legacy_warning.returncode == 0 and not legacy_warning.stdout, legacy_warning
    assert any(row["error"] == "BeforeResolutionUnsupported" for row in json.loads(legacy_warning.stderr))
    legacy.unlink()

    # Same directory/path keeps the stock provenance stable. Stock resolves
    # the omitted recommended binding exactly like the explicit spelling.
    omitted_wire = command(stock, "resolve", "--skip-policies", "--format", "json")
    model.write_bytes(explicit)
    explicit_wire = command(stock, "resolve", "--skip-policies", "--format", "json")
    assert omitted_wire.returncode == explicit_wire.returncode == 0
    assert omitted_wire.stdout == explicit_wire.stdout, (omitted_wire, explicit_wire)
    assert json.loads(omitted_wire.stdout)["registry"]["spans"][0]["attributes"][0]["requirement_level"] == "recommended"

    importer = "./cue-native/import-v2-with-authoring-policy.sh"
    plain_import = "./cue-native/import-v2.sh"
    accepted = run(importer, model, policy)
    plain = run(plain_import, "--signals", model)
    assert accepted.returncode == plain.returncode == 0, (accepted, plain)
    assert accepted.stdout == plain.stdout
    model.write_bytes(source)
    rejected = run(importer, model, policy)
    assert rejected.returncode == 1 and not rejected.stdout, rejected
    finding, = json.loads(rejected.stderr)["findings"]
    assert finding == {"id": rule_id, "span": "my.span", "attribute": "my.attr",
                       "path": ["spans", 0, "attributes", 0]}, finding
    unchanged_projection = run(plain_import, "--signals", model)
    assert unchanged_projection.returncode == 0 and unchanged_projection.stdout == plain.stdout

    if not mode:
        candidate = shutil.which(candidate) or str(Path(candidate).resolve(strict=True))
        # Split attrs from consumers to prove that the CLI does not switch to a
        # single-file or canonicalized authorship check.
        header = b"file_format: definition/2\n"
        attributes, marker, remainder = source.partition(b"attribute_groups:\n")
        assert marker
        other = folder / "attrs.yml"
        other.write_bytes(attributes)
        uses = header + marker + remainder
        model.write_bytes(uses)

        def native():
            before = {file.name: file.read_bytes() for file in folder.iterdir()}
            out = command(candidate, "check", "--cue-authoring-policy-file", policy)
            assert not out.stdout and before == {file.name: file.read_bytes() for file in folder.iterdir()}, out
            return out

        deny = native()
        assert deny.returncode == 1, deny
        error, = (row["error"] for row in json.loads(deny.stderr))
        assert error["provenance"] == str(model)
        finding = error["violation"]
        assert finding["id"] == rule_id and finding["signal_type"] == "span" and finding["signal_name"] == "my.span"
        assert finding["context"] == {"phase": "before_resolution", "attribute": "my.attr",
                                     "path": ["spans", 0, "attributes", 0]}, finding

        model.write_bytes(uses.replace(span, explicit.split(sep, 1)[1]))
        accept = native()
        assert accept.returncode == 0, accept
        # Require the scoped rule data; an empty policy is not an explicit opt-in.
        policy.write_text("package registry\nbeforeResolutionPolicy: {}\n")
        empty = native()
        assert empty.returncode == 1 and b"does not satisfy struct.MinFields(1)" in empty.stderr, empty

print("Verified raw span absence vs explicit recommendation, and retained stock V2 policy boundary.")
PY
