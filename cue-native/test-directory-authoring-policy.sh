#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
candidate=$(realpath "${WEAVER_CLI:-target/debug/weaver}")
exec python3 - "$candidate" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

candidate = Path(sys.argv[1])
stage = "missing_explicit_metric_attribute_requirement"
source = Path("tests/v2_check_before_resolution/test.yaml").read_bytes()
assert hashlib.sha256(source).hexdigest() == "dd10eace08cc7ae4cefa6e675300bcaca249b0025a42a6417b89f10f059a0748"

with tempfile.TemporaryDirectory(prefix="weaver-authoring-policy-") as directory:
    root = Path(directory)
    config = root / "empty.toml"
    config.touch()
    manifest_dir = root / "model"
    manifest_dir.mkdir()
    definitions, _, references = source.partition(b"attribute_groups:\n")
    attribute_file = manifest_dir / "z-attributes.yaml"
    attribute_file.write_bytes(definitions)
    model = manifest_dir / "a uses.yml"
    model.write_bytes(b"file_format: definition/2\nattribute_groups:\n" + references)
    authored = model.read_bytes()
    policy = root / "author-policy.cue"
    policy.write_text('package registry\nbeforeResolutionPolicy: explicit_metric_attribute_requirements: "my.metric": true\n')
    post = manifest_dir / "registry-policy.cue"
    post.write_text("package rules\npackagePolicy: metric_brief_period: true\n")
    env = {**os.environ, "NO_COLOR": "1"}

    def run(*options, chosen_policy=policy, path=manifest_dir, cfg=config):
        before = {p.name: p.read_bytes() for p in manifest_dir.iterdir()}
        result = subprocess.run(
            [candidate, "--quiet", "--config", cfg, "registry", "check", "-r", path,
             "--cue-authoring-policy-file", chosen_policy, "--diagnostic-format", "json", *options],
            env=env, capture_output=True, timeout=60,
        )
        assert not result.stdout, result
        assert before == {p.name: p.read_bytes() for p in manifest_dir.iterdir()}, result
        return result

    def denial(result, name, provenance):
        assert result.returncode == 1, result
        row, = json.loads(result.stderr)
        error = row["error"]
        assert error["provenance"] == str(provenance), result
        assert error["violation"]["id"] == name, result
        return error["violation"]

    def error(result, message):
        assert result.returncode != 0 and message in result.stderr.decode(), result
        assert stage not in result.stderr.decode(), result

    # A single staged artifact contains a dormant semantic error and a
    # post-policy violation. Raw authorship takes precedence over both.
    bad_brief = authored.replace(b"A count of something.", b"A count of something")
    broken = bad_brief.replace(b"identity:\n      - ref: my.attr",
                               b"identity:\n      - ref: nonexistent.attribute")
    assert broken != bad_brief != authored
    model.write_bytes(broken)
    finding = denial(run(), stage, model)
    assert finding["signal_name"] == "my.metric" and finding["context"] == {
        "phase": "before_resolution", "attribute": "my.attr",
        "path": ["metrics", 0, "attributes", 0],
    }, finding

    def explicit(data):
        fragment = b"    - ref: my.attr\nspans:"
        assert data.count(fragment) == 1
        return data.replace(fragment, b"    - ref: my.attr\n      requirement_level: recommended\nspans:")

    model.write_bytes(explicit(broken))
    error(run(), "nonexistent.attribute")
    model.write_bytes(explicit(bad_brief))
    denial(run(), "naming_convention_metric_brief_period", post)
    model.write_bytes(explicit(authored))
    assert run().returncode == 0

    # Validation of unused declarations must not be skipped by the selected rule.
    attribute_file.write_bytes(definitions + b"unrecognized: true\n")
    model.write_bytes(authored)
    error(run(), "unrecognized")
    attribute_file.write_bytes(definitions)
    bad_policy = root / "bad-policy.cue"
    bad_policy.write_text('package registry\nbeforeResolutionPolicy: {unknown: true}\n')
    error(run(chosen_policy=bad_policy), "could not evaluate CUE authoring policy")
    link = root / "link.cue"
    link.symlink_to(policy)
    error(run(chosen_policy=link), "regular CUE authoring policy")
    for args in (("--skip-policies",), ("--follow-symlinks",), ("--policy-timeout", "10ms"),
                 ("--v2=false",), ("-p", str(policy))):
        error(run(*args), "does not accept these registry")
    error(run(path="https://example.invalid/source.git"), "requires a flat local V2 registry")
    legacy = manifest_dir / "policy.rego"
    legacy.write_text("package before_resolution\n")
    error(run(), "cannot evaluate a legacy Rego policy")

print("Native directory authoring policy reports the correct phase and preserves source boundaries.")
PY
