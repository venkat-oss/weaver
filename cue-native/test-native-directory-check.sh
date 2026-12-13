#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
root=$PWD
stock=$(realpath "$(command -v "${WEAVER:-weaver}")")
candidate=$(realpath "${WEAVER_CLI:-target/debug/weaver}")
exec python3 - "$root" "$stock" "$candidate" "${1:-}" <<'PY'
import hashlib
import json
from pathlib import Path
import os
import subprocess
import sys
import tempfile

root, stock, candidate = map(Path, sys.argv[1:4])
mode = sys.argv[4]
assert mode in ("", "--engine-free")
original = root / "tests/v2_check_before_resolution"
model = (original / "test.yaml").read_bytes()
rego = (original / "before_resolution_error.rego").read_bytes()
assert hashlib.sha256(model).hexdigest() == "dd10eace08cc7ae4cefa6e675300bcaca249b0025a42a6417b89f10f059a0748"
assert hashlib.sha256(rego).hexdigest() == "0e6ffd502eb3c003a4badd34dc8b3c2ac7a5f2699f14aed92aadeefa919c32fb"
assert subprocess.check_output([stock, "--version"]) == b"weaver 0.29.0\n"
env = {k: v for k, v in os.environ.items() if not k.startswith("WEAVER_")}
env["NO_COLOR"] = "1"

with tempfile.TemporaryDirectory(prefix="native-directory-policy-") as td:
    work = Path(td)
    config = work / "empty.toml"
    config.touch()

    def snapshot(folder):
        return {p.name: ("link", os.readlink(p)) if p.is_symlink() else
                ("file", p.read_bytes()) if p.is_file() else ("dir", sorted(q.name for q in p.iterdir()))
                for p in folder.iterdir()}

    def run(binary, folder, *args, cwd=work, cfg=config):
        before = snapshot(folder) if folder.is_dir() else None
        output = subprocess.run([binary, "--quiet", "--config", cfg, "registry", "check",
                                 "-r", folder, "--diagnostic-format", "json", *args],
                                cwd=cwd, env=env, capture_output=True, timeout=60)
        assert not output.stdout, (binary, output)
        if before is not None:
            assert snapshot(folder) == before, (binary, output)
        return output

    def make(name, source=model):
        folder = work / name
        folder.mkdir()
        (folder / "test.yaml").write_bytes(source)
        return folder

    def expect_error(out, message):
        assert out.returncode == 1, out
        rows = json.loads(out.stderr)
        assert any(message in row["diagnostic"]["message"] for row in rows), rows
        assert not any("violation" in row.get("error", {}) for row in rows), rows

    plain = make("plain")
    expected = run(stock, plain)
    assert expected.returncode == 0, expected
    assert json.loads(expected.stderr)[0]["error"] == {
        "FailToResolveDefinition": {"UnstableFileFormat": {
            "file_format": "definition/2", "provenance": str(plain / "test.yaml")}}}
    observed = run(candidate, plain)
    # No --v2, --cue-file, policy, or skip flag: qualification in each build.
    assert observed.returncode == 0 and observed.stderr == expected.stderr, observed

    # Human progress and machine diagnostics are separate. The ordinary
    # native and legacy routes announce the same check before intake.
    def nonquiet(binary, *args):
        before = snapshot(plain)
        output = subprocess.run([binary, "--config", config, "registry", "check",
                                 "-r", plain, "--v2", "--diagnostic-format", "json",
                                 "--diagnostic-stdout", *args],
                                cwd=work, env=env, capture_output=True, timeout=60)
        assert snapshot(plain) == before, (binary, output)
        return output

    start = ["Weaver Registry Check", f"Checking registry `{plain}`"]

    def assert_start(output):
        lines = output.stderr.decode().splitlines()
        assert lines.count(start[0]) == lines.count(start[1]) == 1, output
        index = lines.index(start[0])
        assert lines[index:index + len(start)] == start, output

    stock_normal, candidate_normal = nonquiet(stock), nonquiet(candidate)
    for result in (stock_normal, candidate_normal):
        assert result.returncode == 0 and result.stdout == expected.stderr, result
        assert_start(result)
    if mode:
        refused = nonquiet(candidate, "--follow-symlinks")
        assert refused.returncode == 1, refused
        assert "does not accept these registry" in json.loads(refused.stdout)[0]["diagnostic"]["message"], refused
        assert not any(line in refused.stderr.decode().splitlines() for line in start), refused

    readme = plain / "README.md"
    readme.write_text("Not a registry definition.\n")
    for binary in (stock, candidate):
        documented = run(binary, plain)
        assert documented.returncode == 0 and documented.stderr == expected.stderr, documented
    readme.unlink()

    # Only the canonical spelling is metadata in an ordinary V2 directory.
    # The same .yml basename is valid when its content is an authored model.
    metadata = ("file_format: definition_manifest/2.0\n"
                "schema_url: https://example.test/directory/1.0.0\n")
    alias_manifest = make("alias-manifest")
    (alias_manifest / "manifest.yml").write_text(metadata)
    assert run(stock, alias_manifest).returncode == run(candidate, alias_manifest).returncode == 1
    (alias_manifest / "manifest.yaml").write_text(metadata)
    assert run(stock, alias_manifest).returncode == run(candidate, alias_manifest).returncode == 1
    alias_model = work / "alias-model"
    alias_model.mkdir()
    (alias_model / "manifest.yml").write_bytes(model)
    for with_canonical in (False, True):
        if with_canonical:
            (alias_model / "manifest.yaml").write_text(metadata)
        stock_alias = run(stock, alias_model)
        candidate_alias = run(candidate, alias_model)
        assert stock_alias.returncode == candidate_alias.returncode == 0
        assert stock_alias.stderr == candidate_alias.stderr

    # With canonical metadata present, stock does not read legacy metadata,
    # even if its contents are invalid YAML or look like another definition.
    shadow = make("shadowed-legacy")
    (shadow / "manifest.yaml").write_text(metadata)
    legacy = shadow / "registry_manifest.yaml"
    baseline = run(stock, shadow)
    for content in ("schema_url: https://example.test/legacy/0.1.0\n", "[malformed", model.decode()):
        legacy.write_text(content)
        for binary in (stock, candidate):
            observed = run(binary, shadow)
            assert observed.returncode == 0 and observed.stderr == baseline.stderr
        assert legacy.read_text() == content
    legacy.write_text("schema_url: https://example.test/legacy/0.1.0\n")
    (shadow / "manifest.yaml").write_text("[malformed")
    assert run(stock, shadow).returncode == run(candidate, shadow).returncode == 1
    (shadow / "manifest.yaml").write_text(metadata)
    legacy.unlink()
    legacy.symlink_to(shadow / "manifest.yaml")
    if mode:
        expect_error(run(candidate, shadow), "requires regular files")

    # Split untouched declarations across two files. The second file owns the
    # references to attributes in the first, so per-file validation is wrong.
    header = b"file_format: definition/2\n"
    declarations, _, uses = model.partition(b"attribute_groups:\n")
    assert uses
    split = work / "split"
    split.mkdir()
    use_file = split / "a usages.yml"
    use_file.write_bytes(header + b"attribute_groups:\n" + uses)
    (split / "z-attributes.yaml").write_bytes(declarations)
    expected_split = run(stock, split)
    observed_split = run(candidate, split)
    assert expected_split.returncode == observed_split.returncode == 0, (expected_split, observed_split)
    # Stock loads files concurrently and can reverse the warning order.
    def authored_path(row):
        return row["error"]["FailToResolveDefinition"]["UnstableFileFormat"]["provenance"]
    stock_warnings = sorted(json.loads(expected_split.stderr), key=authored_path)
    native_warnings = json.loads(observed_split.stderr)
    assert sorted(native_warnings, key=authored_path) == stock_warnings
    assert [authored_path(row) for row in stock_warnings] == [str(use_file), str(split / "z-attributes.yaml")]
    if mode:
        assert native_warnings == stock_warnings, native_warnings

    before = make("pristine-before")
    (before / "before_resolution_error.rego").write_bytes(rego)
    stock_before = run(stock, before, "--v2")
    assert stock_before.returncode == 0, stock_before
    assert any(x["error"] == "BeforeResolutionUnsupported" for x in json.loads(stock_before.stderr))
    if not mode:
        legacy_before = run(candidate, before, "--v2")
        assert legacy_before.returncode == 0 and legacy_before.stderr == stock_before.stderr, legacy_before
    else:
        expect_error(run(candidate, before), "cannot evaluate a legacy Rego policy")

    # An ordinary CUE policy directory opts in through its authored file,
    # not through additional CLI flags. The original metric brief is valid.
    unmet = make("metric-no-ending", model.replace(b"A count of something.", b"A count of something"))
    policy = unmet / "registry-policy.cue"
    policy.write_text('package rules\npackagePolicy: metric_brief_period: true\n')
    if not mode:
        # The Rego-enabled build still routes ordinary input exactly as stock.
        legacy = run(candidate, unmet)
        stock_legacy = run(stock, unmet)
        assert legacy.returncode == stock_legacy.returncode == 0 and legacy.stderr == stock_legacy.stderr
        print("Native directory adapter leaves the ordinary stock legacy path unchanged.")
        sys.exit(0)

    accepted = make("metric-good-brief")
    (accepted / policy.name).write_bytes(policy.read_bytes())
    good = run(candidate, accepted)
    assert good.returncode == 0, good
    bad = run(candidate, unmet)
    assert bad.returncode == 1, bad
    error, = [row["error"] for row in json.loads(bad.stderr)]
    assert error["provenance"] == str(policy)
    assert error["violation"]["id"] == "naming_convention_metric_brief_period"
    assert error["violation"]["signal_name"] == "my.metric"
    assert error["violation"]["context"] == {"brief": "A count of something"}

    # A manifest must be typed and dependency-free; unknown metadata is not
    # silently dropped. Duplicate keys, extra docs, and extra artifacts fail.
    manifest = plain / "manifest.yaml"
    manifest.write_text("file_format: definition_manifest/2.0\nschema_url: https://example.test/schemas/1.0.0\n"
                        "stability: stable\ndependencies: []\n")
    valid_manifest = run(candidate, plain)
    assert valid_manifest.returncode == 0, valid_manifest
    manifest.write_text(manifest.read_text().replace("dependencies: []",
                        "dependencies: [{schema_url: 'https://example.test/dep/1.0.0'}]"))
    expect_error(run(candidate, plain), "dependencies")
    manifest.unlink()

    duplicate = make("duplicate", model.replace(b"file_format: definition/2",
                                                  b"file_format: definition/2\nfile_format: definition/2"))
    expect_error(run(candidate, duplicate), "duplicate")
    multi = make("multi", model + b"\n---\n" + model)
    out = run(candidate, multi)
    assert out.returncode == 1 and out.stderr
    extra = make("extra")
    (extra / "notes.md").write_text("unrecognized side file")
    expect_error(run(candidate, extra), "unsupported local directory check entry")
    symlink = make("symlink")
    (symlink / "extra.yaml").symlink_to(plain / "test.yaml")
    expect_error(run(candidate, symlink), "requires regular files")
    readme_link = make("readme-link")
    (readme_link / "README.md").symlink_to(plain / "test.yaml")
    expect_error(run(candidate, readme_link), "requires regular files")
    duplicate_model = make("multi-file-duplicate")
    (duplicate_model / "also.yml").write_bytes(model)
    # Equal declarations still collide by identity before map materialization.
    expect_error(run(candidate, duplicate_model), "_attributeKeys")

    malformed = split / "broken.yaml"
    malformed.write_bytes(header + b"unknown_top_level_member: true\n")
    expect_error(run(candidate, split), "broken.yaml")
    malformed.write_bytes(header + b"---\n" + header)
    expect_error(run(candidate, split), "broken.yaml")
    malformed.unlink()

    too_many = work / "too-many"
    too_many.mkdir()
    for index in range(33):
        (too_many / f"{index}.yaml").write_bytes(header)
    expect_error(run(candidate, too_many), "requires 1 to 32 authored V2 definition files")
    empty = work / "empty"
    empty.mkdir()
    expect_error(run(candidate, empty), "requires 1 to 32 authored V2 definition files")

    valid_model = use_file.read_bytes()
    use_file.write_bytes(valid_model.replace(b"A count of something.", b"A count of something"))
    (split / "registry-policy.cue").write_bytes(policy.read_bytes())
    denied = run(candidate, split)
    finding, = [row["error"] for row in json.loads(denied.stderr)]
    assert denied.returncode == 1 and finding["violation"]["signal_name"] == "my.metric", denied
    assert finding["provenance"] == str(split / "registry-policy.cue"), denied
    use_file.write_bytes(valid_model)
    policy_accepted = run(candidate, split)
    assert policy_accepted.returncode == 0 and policy_accepted.stderr == observed_split.stderr, policy_accepted

    unsupported = make("unsupported-policy")
    (unsupported / policy.name).write_text('package rules\npackagePolicy: metric_brief_period: true\n'
                                           'registry: injected: true\n')
    expect_error(run(candidate, unsupported), "must export only a packagePolicy")
    (unsupported / policy.name).write_text('package rules\npackagePolicy: unknown_rule: true\n')
    expect_error(run(candidate, unsupported), "field not allowed")

    expect_error(run(candidate, plain, "--v2=false"), "does not accept these registry")
    expect_error(run(candidate, plain, "--follow-symlinks"), "does not accept these registry")
    archive = work / "missing.tar.gz"
    restricted = run(candidate, archive)
    assert restricted.returncode == 1 and b"rego_unavailable" in restricted.stderr, restricted
    custom = run(candidate, plain, "-p", work / "missing.rego")
    assert custom.returncode == 1 and b"rego_unavailable" in custom.stderr, custom
    print("Engine-free ordinary local check verifies CUE scope, policy and source-preserving refusals.")
PY
