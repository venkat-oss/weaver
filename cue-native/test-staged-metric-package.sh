#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
exec python3 - <<'PY'
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

repo = Path.cwd()
stock = shutil.which(os.getenv("WEAVER", "weaver"))
cue = shutil.which(os.getenv("CUE", "cue"))
assert stock and cue
fixture = repo / "crates/weaver_resolver/data/transitive-provenance/main/registry"
publisher = repo / "cue-native/package-staged-metric.sh"


def decode(path):
    return json.loads(subprocess.check_output([cue, "export", path], timeout=20))


with tempfile.TemporaryDirectory(prefix="weaver-staged-metric-package-") as directory:
    root = Path(directory)
    evidence = root / "oracle"
    subprocess.run([repo / "cue-native/test-staged-dependency-payload.sh", "--stock-only",
                    "--evidence", evidence], check=True, timeout=120)
    source = evidence / "transitive-provenance"
    oracle = source / "stock/package"
    middle, leaf = (source / f"providers/{name}" for name in ("middle", "base"))
    published = root / "native"
    manifest, model = (fixture / name for name in ("manifest.yaml", "imports.yaml"))

    # Capture the exact verified seed emitted by the unmodified staged publisher.
    wrapper = root / "cue-wrapper"
    seed = root / "metric-seed.json"
    wrapper.write_text("""#!/bin/sh
set -eu
for arg in "$@"; do
    if [ "$arg" = "stagedPublicationSeed" ]; then
        "$REAL_CUE" "$@" >"$CAPTURED_SEED"
        cat "$CAPTURED_SEED"
        exit
    fi
done
exec "$REAL_CUE" "$@"
""")
    wrapper.chmod(0o700)

    def publish(output, root_manifest=manifest, root_model=model, a=middle, b=leaf, error=None,
                capture=False):
        env = dict(os.environ, CUE=str(wrapper) if capture else cue,
                   REAL_CUE=cue, CAPTURED_SEED=str(seed))
        got = subprocess.run([publisher, output, root_manifest, root_model, a, b],
                             capture_output=True, timeout=30, env=env)
        assert not got.stdout, got
        if error:
            assert got.returncode != 0 and error.encode() in got.stderr, got
        else:
            assert got.returncode == 0 and not got.stderr, got

    publish(published, capture=True)
    repeat = root / "reversed"
    publish(repeat, a=leaf, b=middle)
    before = {}
    for name in ("manifest.yaml", "resolved.yaml"):
        assert decode(published / name) == decode(oracle / name), name
        before[name] = (published / name).read_bytes()
        assert before[name] == (repeat / name).read_bytes(), name
    assert {file.name for file in published.iterdir()} == set(before)
    assert decode(published / "manifest.yaml")["dependencies"] == [
        {"schema_url": "https://example.com/middle/0.1.0"}
    ]

    def assert_binding(wire):
        assert wire["registry"]["attributes"] == []
        metric, = wire["registry"]["metrics"]
        refinement, = wire["refinements"]["metrics"]
        assert refinement == {**metric, "id": "base.uptime"}
        assert metric["name"] == "base.uptime" and "requirement_level" not in metric
        use, = metric["attributes"]
        assert use["requirement_level"] == "recommended"
        attribute = wire["attribute_catalog"][use["base"]]
        assert attribute["key"] == "base.host.id"
        assert attribute["examples"] == ["abc123"]
        for row in (attribute, metric, refinement):
            assert wire["dependencies"][row["provenance"]["source"]] == "https://example.com/base/1.0.0"

    assert_binding(decode(published / "resolved.yaml"))
    canonical = root / "canonical.cue"
    canonical.write_text(
        "package registry\n_stagedPublication: " + seed.read_text()
        + "\npublication: _stagedPublication.publication"
        + "\nregistry: metric_import: _stagedPublication.verified.metric_import"
        + "\ndependencyInputs: metricProvider: _stagedPublication.verified.metric_provider\n"
    )
    source_policy = root / "metric-policy.cue"
    source_policy.write_text("""package registry
let host = "base.host"
packagePolicy: rules: metric_host_binding: {
    select: {
        kind: "metric_binding"
        attribute: host + ".id"
        requirement: "recommended"
    }
    diagnostic: {level: "violation", message: "Staged metric binding denied."}
}
""")
    allowed_policy = root / "allowed-policy.cue"
    allowed_policy.write_text(source_policy.read_text().replace('"recommended"', '"required"'))
    foreign = root / "foreign-policy.cue"
    foreign.write_text(source_policy.read_text() + '\nregistry: spans: {}\n')
    hidden = root / "hidden-policy.cue"
    hidden.write_text(source_policy.read_text() + '\n_stagedPublication: 0\n')
    detached = root / "detached-reference.cue"
    detached.write_text(source_policy.read_text().replace(
        'host + ".id"', 'resolvedRegistry.metrics["base.uptime"].name'))

    def normalize(file):
        completed = subprocess.run(
            [cue, "export", "--out", "json", file], cwd=root, timeout=20, capture_output=True,
            env=dict(os.environ, CUE_REGISTRY="none", CUE_CACHE_DIR=str(root / "policy-cache")),
        )
        if completed.returncode != 0:
            raise ValueError(completed.stderr)
        parsed = json.loads(completed.stdout)
        if set(parsed) != {"packagePolicy"} or not isinstance(parsed["packagePolicy"], dict):
            raise ValueError("expected only the packagePolicy object")
        return b"package registry\n" + completed.stdout

    assert normalize(hidden) == normalize(source_policy)
    for invalid_policy in (foreign, detached):
        try:
            normalize(invalid_policy)
            raise AssertionError("cross-stage input unexpectedly survived")
        except ValueError:
            pass
    policy_data = root / "policy-data.cue"
    inputs = [repo / "cue-native" / (module + ".cue")
              for module in ("registry", "materialized", "package-policy")]
    inputs += [canonical, policy_data]
    policy_data.write_bytes(normalize(source_policy))
    subprocess.run([cue, "vet", "-c", *inputs], check=True, timeout=20)
    findings = json.loads(subprocess.check_output(
        [cue, "export", *inputs, "-e", "packageFindings"], timeout=20))
    assert findings == [{
        "id": "metric_host_binding", "level": "violation", "context": {"attr": "base.host.id"},
        "message": "Staged metric binding denied.", "signal_type": "metric", "signal_name": "base.uptime",
    }], findings
    policy_data.write_bytes(normalize(allowed_policy))
    assert json.loads(subprocess.check_output(
        [cue, "export", *inputs, "-e", "packageFindings"], timeout=20)) == []
    instrument_policy = root / "instrument-policy.cue"
    for instrument, expected in (("gauge", findings), ("counter", [])):
        instrument_policy.write_text(source_policy.read_text().replace(
            'requirement: "recommended"', f'requirement: "recommended"\n        instrument: "{instrument}"'))
        policy_data.write_bytes(normalize(instrument_policy))
        assert json.loads(subprocess.check_output(
            [cue, "export", *inputs, "-e", "packageFindings"], timeout=20)) == expected
    instrument_policy.write_text(source_policy.read_text().replace(
        'requirement: "recommended"', 'requirement: "recommended"\n        instrument: true'))
    policy_data.write_bytes(normalize(instrument_policy))
    assert subprocess.run([cue, "vet", "-c", *inputs], timeout=20, capture_output=True).returncode != 0

    # Stock must consume each independently emitted root through the same
    # authored downstream import and explicit local overrides.
    next_reg = root / "downstream"
    next_reg.mkdir()
    (next_reg / "imports.yaml").write_bytes(model.read_bytes())
    (next_reg / "manifest.yaml").write_text(
        "file_format: definition_manifest/2.0\nschema_url: https://example.com/final/1.0.0\n"
        "dependencies:\n  - schema_url: https://example.com/main/0.1.0\n"
    )
    downstream = []
    for label, imported in (("native", published), ("stock", oracle)):
        cfg = root / f"{label}.toml"
        cfg.write_text(
            "[resolve.schema_url_overrides]\n"
            f'"https://example.com/main/0.1.0" = {json.dumps(str(imported))}\n'
            f'"https://example.com/middle/0.1.0" = {json.dumps(str(middle))}\n'
            f'"https://example.com/base/1.0.0" = {json.dumps(str(leaf))}\n'
        )
        output = root / f"read-{label}"
        got = subprocess.run(
            [stock, "--quiet", "--config", cfg, "registry", "package", "--v2", "--skip-policies",
             "-r", next_reg, "-o", output, "--resolved-registry-uri", "resolved.yaml"],
            capture_output=True, timeout=30,
        )
        assert got.returncode == 0, got
        downstream.append(tuple(decode(output / n) for n in ("manifest.yaml", "resolved.yaml")))
    assert downstream[0] == downstream[1]
    assert_binding(downstream[0][1])

    missing = root / "refused"
    publish(missing, b=root / "missing-leaf", error="Expected regular artifact")
    publish(missing, b=middle, error="duplicate exact manifest owner")
    publish(missing, root_manifest=oracle / "manifest.yaml", error="file_format")
    unsupported = root / "unsupported.yaml"
    unsupported.write_text("file_format: definition/2\nimports: {metrics: ['base.*']}\n")
    publish(missing, root_model=unsupported, error="invalid value")
    unsupported.write_bytes(model.read_bytes() + b"\n---\nfile_format: definition/2\n")
    publish(missing, root_model=unsupported, error="incompatible list lengths")
    unsupported.write_bytes(model.read_bytes() + b"\nattributes: []\n")
    publish(missing, root_model=unsupported, error="field not allowed")

    forged = root / "forged"
    shutil.copytree(middle, forged)
    (forged / "resolved.yaml").write_bytes((forged / "resolved.yaml").read_bytes().replace(
        b"Uptime metric defined in base.", b"Injected metric brief."
    ))
    publish(missing, a=forged, error="staged offer payload differs")
    publish(published, a=forged, error="Output already exists")
    assert not missing.exists()
    assert {name: (published / name).read_bytes() for name in before} == before
    assert not list(root.glob(".weaver-cue.*"))


    if candidate := os.getenv("WEAVER_CLI"):
        # The ordinary CLI must enforce stricter YAML syntax, while using
        # the same canonical publication as the independently tested shell.
        for path in (manifest, model):
            shutil.copyfile(path, root / path.name)
        request = root / "request.json"
        plan = {
            "root_manifest": manifest.name,
            "root_definition": model.name,
            "providers": [
                {k: str((package / file).relative_to(root))
                 for k, file in (("manifest", "manifest.yaml"), ("wire", "resolved.yaml"))}
                for package in (middle, leaf)
            ],
        }
        config = root / "clean.toml"
        config.touch()

        def cli(output, data=plan, error=None, skip=True, request_path=request,
                resolved_uri="resolved.yaml", policy=None):
            if request_path == request:
                request.write_text(json.dumps(data))
            cmd = [
                candidate, "--quiet", "--config", config, "registry", "package",
                "--v2", "--diagnostic-format", "json", "--staged-metric-request", request_path,
                "--resolved-registry-uri", resolved_uri, "-o", output,
            ]
            if skip:
                cmd.append("--skip-policies")
            if policy:
                cmd.extend(["--cue-policy-file", policy])
            got = subprocess.run(cmd, capture_output=True, timeout=30)
            assert not got.stdout, got
            if error:
                assert got.returncode != 0 and error.encode() in got.stderr, got
            else:
                assert got.returncode == 0 and not got.stderr, got

        cli_output = root / "native-cli"
        cli(cli_output)
        assert {n: decode(cli_output / n) for n in before} == {n: decode(published / n) for n in before}
        custom_uri = root / "native-cli-uri"
        cli(custom_uri, resolved_uri="custom.yaml")
        assert decode(custom_uri / "manifest.yaml")["resolved_registry_uri"] == "custom.yaml"
        assert decode(custom_uri / "resolved.yaml") == decode(cli_output / "resolved.yaml")

        cli(missing, skip=False, error="requires --skip-policies")
        cli(missing, data={**plan, "root_definition": "../imports.yaml"}, error="below the request directory")
        cli(missing, data={**plan, "root_definition": "unsupported.yaml"}, error="field not allowed")
        cli(missing, data={**plan, "providers": plan["providers"][:1]}, error="array of length 2")

        duplicate = root / "duplicate.yaml"
        duplicate.write_bytes(model.read_bytes() + b"\nfile_format: definition/2\n")
        cli(missing, data={**plan, "root_definition": duplicate.name}, error="duplicate")
        alias = root / "alias.yaml"
        alias.symlink_to(root / model.name)
        cli(missing, data={**plan, "root_definition": alias.name}, error="without symlinks")
        alias_request = root / "alias-request.json"
        alias_request.symlink_to(request)
        cli(missing, request_path=alias_request, error="request without symlinks")

        forged_plan = {**plan, "providers": [
            {**plan["providers"][0], "wire": "forged/resolved.yaml"}, plan["providers"][1],
        ]}
        cli(missing, data=forged_plan, error="staged offer payload differs")
        cli(cli_output, error="Failed to write output file")
        allowed = root / "native-allowed"
        cli(allowed, skip=False, policy=allowed_policy)
        for name in before:
            assert (allowed / name).read_bytes() == (cli_output / name).read_bytes()
        refused = root / "not-created" / "output"
        cli(refused, skip=False, policy=source_policy, error="Staged metric binding denied.")
        cli(refused, policy=allowed_policy, error="not both")
        cli(refused, skip=False, policy=foreign, error="expected only the packagePolicy object")
        cli(refused, skip=False, policy=detached, error="could not evaluate standalone staged CUE policy")
        cli(refused, skip=False, policy=allowed_policy, data=forged_plan, error="staged offer payload differs")
        cli(allowed, skip=False, policy=hidden, error="Staged metric binding denied.")
        assert not refused.parent.exists()
        for name in before:
            assert (allowed / name).read_bytes() == (cli_output / name).read_bytes()
        assert not missing.exists()
        assert {n: decode(cli_output / n) for n in before} == {n: decode(published / n) for n in before}

print("Staged authored metric publication matches stock, including downstream readback and refusals.")
PY
