#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
stock=$(realpath "$(command -v "${WEAVER:-weaver}")")
candidate=$(realpath "${WEAVER_CLI:-target/debug/weaver}")
exec python3 - "$stock" "$candidate" "${1:-}" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

stock, candidate = map(Path, sys.argv[1:3])
engine_free = sys.argv[3] == "--engine-free"
assert sys.argv[3] in ("", "--engine-free")
assert subprocess.check_output([stock, "--version"]) == b"weaver 0.29.0\n"
cue = os.environ.get("CUE", "cue")
repo = Path.cwd()
authored = (repo / "tests/v2_check_before_resolution/test.yaml").read_bytes()
assert hashlib.sha256(authored).hexdigest() == "dd10eace08cc7ae4cefa6e675300bcaca249b0025a42a6417b89f10f059a0748"
definitions, marker, references = authored.partition(b"attribute_groups:\n")
assert marker and references
header = b"file_format: definition/2\n"
owner = "https://example.test/directory/1.0.0"
manifest = f"file_format: definition_manifest/2.0\nschema_url: {owner}\ndescription: Authored across two files.\n"

with tempfile.TemporaryDirectory(prefix="directory-publication-") as temporary:
    work = Path(temporary)
    config = work / "empty.toml"
    config.touch()
    env = {**os.environ, "NO_COLOR": "1"}

    def create(name, stability=None):
        source = work / name
        source.mkdir()
        (source / "z-attributes.yaml").write_bytes(definitions)
        (source / "a uses.yml").write_bytes(header + marker + references)
        (source / "manifest.yaml").write_text(
            manifest + (f"stability: {stability}\n" if stability else ""))
        return source

    def invoke(binary, source, output, *args, environment=env):
        result = subprocess.run(
            [binary, "--quiet", "--config", config, "registry", "package", "--v2",
             "-r", source, "--diagnostic-format", "json", "--resolved-registry-uri",
             "resolved.yaml", "-o", output, *args], cwd=work, env=environment,
            capture_output=True, timeout=60)
        assert not result.stdout, result
        return result

    def load(file):
        return json.loads(subprocess.check_output([cue, "export", file], timeout=30))

    def inspect(folder):
        assert {item.name for item in folder.iterdir()} == {"manifest.yaml", "resolved.yaml"}
        return tuple(load(folder / name) for name in ("manifest.yaml", "resolved.yaml"))

    def warning_key(record):
        return record["error"]["FailToResolveDefinition"]["UnstableFileFormat"]["provenance"]

    def refusal(source, output, message, *args, environment=env, violation=None):
        before = {p.name: (p.read_bytes(), p.stat().st_ino, p.stat().st_mtime_ns)
                  for p in output.iterdir()} if output.is_dir() else None
        result = invoke(candidate, source, output, *args, environment=environment)
        assert result.returncode == 1, result
        diagnostics = json.loads(result.stderr)
        if violation:
            assert any(row["error"].get("violation", {}).get("id") == violation
                       and row["error"]["provenance"] == str(source / "registry-policy.cue")
                       for row in diagnostics), diagnostics
        else:
            assert any(message in row["diagnostic"]["message"] for row in diagnostics), diagnostics
        if before is None:
            assert not output.exists() and not output.is_symlink()
        else:
            assert before == {p.name: (p.read_bytes(), p.stat().st_ino, p.stat().st_mtime_ns)
                              for p in output.iterdir()}

    for stability in (None, "stable", "development"):
        label = stability or "omitted"
        source = create(label, stability)
        expected, actual = work / f"{label}-stock", work / f"{label}-candidate"
        stock_result = invoke(stock, source, expected)
        actual_result = invoke(candidate, source, actual)
        assert stock_result.returncode == actual_result.returncode == 0, (stock_result, actual_result)
        assert inspect(actual) == inspect(expected), (inspect(actual), inspect(expected))
        assert inspect(actual)[0]["stability"] == (stability or "development")
        warnings = sorted(json.loads(stock_result.stderr), key=warning_key)
        assert len(warnings) == 2
        reported = json.loads(actual_result.stderr)
        assert sorted(reported, key=warning_key) == warnings
        if engine_free:
            assert reported == warnings
            refusal(source, actual, "Failed to write output file")

    source = create("readme", "stable")
    pristine = work / "pristine"
    documented = work / "documented"
    plain_result = invoke(candidate, source, pristine)
    assert plain_result.returncode == 0, plain_result
    readme = source / "README.md"
    readme.write_text("Not a registry definition.\n")
    with_readme = invoke(candidate, source, documented)
    assert with_readme.returncode == 0, with_readme
    assert sorted(json.loads(plain_result.stderr), key=warning_key) == sorted(
        json.loads(with_readme.stderr), key=warning_key)
    assert all((pristine / name).read_bytes() == (documented / name).read_bytes()
               for name in ("manifest.yaml", "resolved.yaml"))
    stock_documented = work / "stock-documented"
    stock_result = invoke(stock, source, stock_documented)
    assert stock_result.returncode == 0, stock_result
    assert inspect(stock_documented) == inspect(documented)
    if engine_free:
        refusal(source, documented, "Failed to write output file")
    assert readme.read_text() == "Not a registry definition.\n"


    # Preserve the catalog rows and reference indices when a binding adds a
    # note without changing the canonical attribute key.
    left = '''  - name: demo.alpha
    instrument: counter
    unit: "{request}"
    stability: stable
    brief: Alpha requests.
    requirement_level: recommended
    attributes:
      - ref: demo.label
        requirement_level: required
        note: The first refinement.
'''
    right = left.replace("alpha", "beta").replace("Alpha", "Beta").replace("first", "second")
    definitions_with_notes = '''file_format: definition/2
attributes:
  - key: demo.label
    type: string
    stability: stable
    brief: The label.
metrics:
'''
    witnesses = []
    for label, bindings in (("forward", left + right), ("reversed", right + left)):
        source = work / f"note-catalog-{label}"
        source.mkdir()
        (source / "manifest.yaml").write_text(manifest + "stability: stable\n")
        (source / "model.yaml").write_text(definitions_with_notes + bindings)
        expected, actual = work / f"{label}-stock", work / f"{label}-candidate"
        stock_result = invoke(stock, source, expected)
        actual_result = invoke(candidate, source, actual)
        assert stock_result.returncode == actual_result.returncode == 0, (stock_result, actual_result)
        assert inspect(actual) == inspect(expected), (inspect(actual), inspect(expected))
        _, resolved = inspect(actual)
        assert [row.get("note") for row in resolved["attribute_catalog"]] == [
            None, "The first refinement.", "The second refinement."]
        assert [(m["name"], m["attributes"][0]["base"]) for m in resolved["registry"]["metrics"]] == [
            ("demo.alpha", 1), ("demo.beta", 2)]
        witnesses.append(resolved)
    assert witnesses[0] == witnesses[1]

    # Absent string examples precede scalar examples; compare raw UTF-8, not
    # their JSON escape sequences. Preserve wire values and the reference index.
    alpha = left.replace("note: The first refinement.", 'examples: "Z"')
    beta = right.replace("note: The second refinement.", r'examples: "\na"')
    gamma = beta.replace("beta", "gamma").replace("Beta", "Gamma").replace(
        r'examples: "\na"', 'examples: ["Z"]')
    delta = alpha.replace("alpha", "delta").replace("Alpha", "Delta").replace('"Z"', '"é"')
    authored_examples = (alpha, beta, gamma, delta)
    for order, bindings in (("forward", authored_examples), ("reversed", reversed(authored_examples))):
        source = work / f"example-catalog-{order}"
        source.mkdir()
        (source / "manifest.yaml").write_text(manifest + "stability: stable\n")
        (source / "model.yaml").write_text(definitions_with_notes + "".join(bindings))
        expected, actual = work / f"examples-{order}-stock", work / f"examples-{order}-candidate"
        stock_result = invoke(stock, source, expected)
        actual_result = invoke(candidate, source, actual)
        assert stock_result.returncode == actual_result.returncode == 0, (stock_result, actual_result)
        assert inspect(actual) == inspect(expected), (inspect(actual), inspect(expected))
        _, resolved = inspect(actual)
        assert [row.get("examples") for row in resolved["attribute_catalog"]] == [None, "\na", "Z", "é", ["Z"]]
        assert [(m["name"], m["attributes"][0]["base"]) for m in resolved["registry"]["metrics"]] == [
            ("demo.alpha", 2), ("demo.beta", 1), ("demo.delta", 3), ("demo.gamma", 4)]

    # Match stock's lexicographic Vec<String> order, including shorter
    # shared prefixes and strings that JSON would sort by their escape.
    vectors = [("",), ("", "/"), ("\na",), ("/",), ("Z",), ("Z", ""), ("Z", "x"),
               ("ZZ",), ("é",)]
    vector_bindings = [left.replace("demo.alpha", f"demo.vector_{i}").replace(
        "note: The first refinement.", f"examples: {json.dumps(list(values))}")
        for i, values in enumerate(vectors)]
    for order, bindings in (("forward", vector_bindings), ("reversed", reversed(vector_bindings))):
        source = work / f"vector-catalog-{order}"
        source.mkdir()
        (source / "manifest.yaml").write_text(manifest + "stability: stable\n")
        (source / "model.yaml").write_text(definitions_with_notes + "".join(bindings))
        expected, actual = work / f"vectors-{order}-stock", work / f"vectors-{order}-candidate"
        stock_result = invoke(stock, source, expected)
        actual_result = invoke(candidate, source, actual)
        assert stock_result.returncode == actual_result.returncode == 0, (stock_result, actual_result)
        assert inspect(actual) == inspect(expected), (inspect(actual), inspect(expected))
        _, resolved = inspect(actual)
        assert [row.get("examples") for row in resolved["attribute_catalog"]] == [
            None, *(list(values) for values in vectors)]
        assert [(m["name"], m["attributes"][0]["base"]) for m in resolved["registry"]["metrics"]] == [
            (f"demo.vector_{i}", i + 1) for i in range(len(vectors))]

    # A .yml alias cannot authorize publication. A legitimate definition
    # of that name still participates when canonical metadata is present.
    alias = work / "manifest-alias"
    alias.mkdir()
    (alias / "model.yaml").write_bytes(authored)
    (alias / "manifest.yml").write_text(manifest + "stability: stable\n")
    missing = work / "missing-canonical"
    assert invoke(stock, alias, missing).returncode == 1 and not missing.exists()
    refusal(alias, missing, "does not contain a manifest file")
    (alias / "manifest.yaml").write_text(manifest + "stability: stable\n")
    assert invoke(stock, alias, missing).returncode == 1 and not missing.exists()
    assert invoke(candidate, alias, missing).returncode == 1 and not missing.exists()
    (alias / "manifest.yml").write_bytes(authored)
    (alias / "model.yaml").unlink()
    alias_stock, alias_candidate = work / "valid-alias-stock", work / "valid-alias-candidate"
    assert invoke(stock, alias, alias_stock).returncode == 0
    assert invoke(candidate, alias, alias_candidate).returncode == 0
    assert inspect(alias_candidate) == inspect(alias_stock)

    # Canonical metadata takes precedence over a regular legacy manifest.
    shadow = work / "shadowed-legacy"
    shadow.mkdir()
    (shadow / "manifest.yaml").write_text(manifest + "stability: stable\n")
    (shadow / "model.yaml").write_bytes(authored)
    unshadowed = work / "without-legacy"
    assert invoke(stock, shadow, unshadowed).returncode == 0
    legacy = shadow / "registry_manifest.yaml"
    for i, content in enumerate(("schema_url: https://example.test/legacy/0.1.0\n", "[malformed")):
        legacy.write_text(content)
        stock_shadow = work / f"stock-shadow-{i}"
        candidate_shadow = work / f"candidate-shadow-{i}"
        assert invoke(stock, shadow, stock_shadow).returncode == 0
        assert invoke(candidate, shadow, candidate_shadow).returncode == 0
        assert inspect(stock_shadow) == inspect(candidate_shadow) == inspect(unshadowed)
        assert legacy.read_text() == content
    legacy.write_text("schema_url: https://example.test/legacy/0.1.0\n")
    (shadow / "manifest.yaml").write_text("[malformed")
    malformed = work / "malformed-canonical"
    assert invoke(stock, shadow, malformed).returncode == 1 and not malformed.exists()
    assert invoke(candidate, shadow, malformed).returncode == 1 and not malformed.exists()
    (shadow / "manifest.yaml").write_text(manifest + "stability: stable\n")
    legacy.unlink()
    legacy.symlink_to(shadow / "manifest.yaml")
    if engine_free:
        refusal(shadow, work / "legacy-link-refused", "requires regular files")

    # A separately authored stock consumer resolves the CUE package by owner.
    consumer = work / "consumer"
    consumer.mkdir()
    (consumer / "manifest.yaml").write_text(
        f"file_format: definition_manifest/2.0\nschema_url: https://example.test/consumer/1.0.0\n"
        f"dependencies:\n  - schema_url: {owner}\n    registry_path: '{work / 'stable-candidate'}'\n")
    (consumer / "model.yaml").write_text(
        header.decode() + "metrics:\n  - name: app.requests\n    brief: App requests.\n"
        "    instrument: counter\n    unit: 1\n    stability: stable\n"
        "    requirement_level: recommended\n    attributes:\n      - ref: my.attr\n"
        "        requirement_level: required\n")
    model = consumer / "model.yaml"
    model.write_text(model.read_text().replace("unit: 1", 'unit: "1"'))
    downstream = work / "downstream"
    result = invoke(stock, consumer, downstream)
    assert result.returncode == 0, result
    _, resolved = inspect(downstream)
    assert resolved["dependencies"] == [owner]
    metric, = resolved["registry"]["metrics"]
    bound, = metric["attributes"]
    assert resolved["attribute_catalog"][bound["base"]]["key"] == "my.attr"

    # CUE v0.18 and the legacy decoder disagree on decimal-looking scalars
    # with leading zeroes. The ordinary build
    # retains its legacy value, while the native route refuses before writing.
    scalar_cases = (
        ("octal-drift", "-0123", "int", -123.0, True),
        ("decimal-drift", "08", "string", 8.0, True),
        ("zero-type-drift", "00", "int", 0.0, True),
        ("quoted-text", '"-0123"', "string", "-0123", False),
        ("decimal-fraction", "01289.5", "double", 1289.5, False),
    )
    for label, token, kind, value, ambiguous in scalar_cases:
        source = work / label
        source.mkdir()
        (source / "manifest.yaml").write_text(manifest + "stability: stable\n")
        model_path = source / "model.yaml"
        model_bytes = header + (
            f"attributes:\n  - key: demo.example\n    type: {kind}\n"
            f"    stability: stable\n    brief: Numeric example.\n    examples: {token}\n"
        ).encode()
        model_path.write_bytes(model_bytes)
        expected, actual = work / f"{label}-stock", work / f"{label}-candidate"
        stock_result = invoke(stock, source, expected)
        assert stock_result.returncode == 0, (label, stock_result)
        example = inspect(expected)[1]["attribute_catalog"][0]["examples"]
        assert type(example) is type(value) and example == value, (label, example)
        if engine_free and ambiguous:
            message = "ambiguous leading-zero YAML integer"
            refusal(source, actual, message)
            refusal(source, work / "stable-candidate", message)
        else:
            result = invoke(candidate, source, actual)
            assert result.returncode == 0, (label, result)
            assert inspect(actual) == inspect(expected), (label, result)
            example = inspect(actual)[1]["attribute_catalog"][0]["examples"]
            assert type(example) is type(value) and example == value, (label, example)
        assert model_path.read_bytes() == model_bytes

    if not engine_free:
        print("Ordinary directory package preserves the default stock path.")
        sys.exit(0)

    output = work / "should-not-exist"
    injected = work / "injected-v1-note-provenance"
    injected.mkdir()
    (injected / "manifest.yaml").write_text(manifest)
    group_model = (repo / "cue-native/testdata/attribute-groups/model.yaml").read_bytes()
    assert group_model.count(b"  - id: lab.internal\n") == 1
    for field, value in (("legacy_clear_binding_notes", b"{lab.code: true}"),
                         ("retain_legacy_catalog", b"true")):
        injected_model = group_model.replace(b"note: Included.", b'note: ""').replace(
            b"  - id: lab.internal\n",
            b"  - id: lab.internal\n    " + field.encode() + b": " + value + b"\n")
        (injected / "model.yaml").write_bytes(injected_model)
        refusal(injected, output, f"authored V2 attribute groups reject {field}")
        refusal(injected, work / "stable-candidate", f"authored V2 attribute groups reject {field}")
        assert (injected / "model.yaml").read_bytes() == injected_model

    plain = create("guards", "stable")
    staged_manifest = plain / "manifest.yaml"
    original_manifest = staged_manifest.read_bytes()
    staged_manifest.unlink()
    refusal(plain, output, "manifest")
    staged_manifest.write_bytes(original_manifest.replace(
        b"definition_manifest/2.0", b"manifest/2.0") + b"resolved_registry_uri: prior.yaml\n")
    refusal(plain, output, "file_format")
    staged_manifest.write_bytes(original_manifest + b"dependencies: [{schema_url: https://dep.test/1.0.0}]\n")
    refusal(plain, output, "dependencies")
    staged_manifest.write_bytes(original_manifest)
    (plain / "manifest.yml").write_bytes(original_manifest)
    # The alias is now decoded as a model, not as second publication metadata.
    refusal(plain, output, "file_format")
    (plain / "manifest.yml").unlink()

    (plain / "notes.md").write_text("unaudited")
    refusal(plain, output, "unsupported local directory")
    (plain / "notes.md").unlink()
    (plain / "README.md").symlink_to(plain / "z-attributes.yaml")
    refusal(plain, output, "requires regular files")
    (plain / "README.md").unlink()
    (plain / "alias.yaml").symlink_to(plain / "z-attributes.yaml")
    refusal(plain, output, "requires regular files")
    (plain / "alias.yaml").unlink()
    refusal(plain, output, "does not accept", "--follow-symlinks")
    refusal(plain, output, "could not decode", environment={**env, "PATH": "/no-cue-in-this-test"})
    (plain / "dup.yaml").write_bytes(definitions)
    refusal(plain, output, "_attributeKeys")
    (plain / "dup.yaml").unlink()
    (plain / "invalid.yaml").write_bytes(header + b"\n---\n" + header)
    refusal(plain, output, "invalid.yaml")
    (plain / "invalid.yaml").unlink()

    local_policy = plain / "registry-policy.cue"
    local_policy.write_text("package rules\npackagePolicy: metric_brief_period: true\n")
    accepted = work / "policy-accepted"
    result = invoke(candidate, plain, accepted)
    assert result.returncode == 0 and inspect(accepted) == inspect(work / "stable-candidate"), result
    (plain / "a uses.yml").write_bytes(
        header + marker + references.replace(b"A count of something.", b"A count of something"))
    refusal(plain, output, "", violation="naming_convention_metric_brief_period")
    refusal(plain, accepted, "", violation="naming_convention_metric_brief_period")
    result = invoke(candidate, plain, output, "--skip-policies")
    assert result.returncode == 0, result
    assert inspect(output)[0]["schema_url"] == owner
    shutil.rmtree(output)
    local_policy.write_text("package rules\npackagePolicy: unrecognized: true\n")
    refusal(plain, output, "unrecognized")
    print("Engine-free directory package: stock parity/readback, native policy, and no-write guards.")
PY
