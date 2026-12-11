#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
exec python3 - <<'PY'
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

root = Path.cwd()
module = root / "cue-native"
cue = Path(shutil.which(os.getenv("CUE", "cue"))).resolve(strict=True)
stock = Path(shutil.which(os.getenv("WEAVER", "weaver"))).resolve(strict=True)
assert hashlib.sha256(stock.read_bytes()).hexdigest() == (
    "480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba"
)
assert hashlib.sha256(cue.read_bytes()).hexdigest() == (
    "b1e73b13d87ed1812de7626108324600f478b9b862bc926f9a360ffd01d19297"
)
fixture = root / "crates/weaver_resolver/data/registry-test-v2-4-refinements/registry/v2-refinements.yaml"
registry_contract = root / "cue-native/registry.cue"
importer = root / "cue-native/import-v2.cue"

with tempfile.TemporaryDirectory(prefix="weaver-metric-config-") as work:
    tmp = Path(work)
    env = {**os.environ, "CUE_REGISTRY": "none", "CUE_CACHE_DIR": str(tmp / "cache")}
    schema = "https://example.test/config-annotations/1.0.0"
    publication = tmp / "publication.cue"
    publication.write_text(f'package registry\npublication: {{schema_url: "{schema}", stability: "stable"}}\n')
    def run(tool, *args, check=True):
        result = subprocess.run([tool, *args], cwd=tmp, env=env, capture_output=True, timeout=45)
        if check:
            assert result.returncode == 0, (result.args, result.stderr.decode())
        return result

    def read_yaml(path):
        return json.loads(run(cue, "export", path).stdout)

    def stage(name, yaml_bytes):
        source = tmp / name
        source.mkdir()
        (source / "manifest.yaml").write_text(
            f"file_format: definition_manifest/2.0\nschema_url: {schema}\nstability: stable\n"
        )
        (source / "model.yaml").write_bytes(yaml_bytes)
        return source

    def stock_package(source, output):
        run(stock, "--quiet", "registry", "package", "--v2", "--skip-policies",
            "--resolved-registry-uri", "resolved.yaml", "-r", source, "-o", output)

    def observations(package, attribute):
        # Keep config absence distinct from an explicitly empty object or null.
        # Stock omits the outer annotations map when it has no namespaces.
        return {row[attribute]: row.get("annotations", {}) for row in package}

    def snapshot(wire):
        return {
            "metrics": observations(wire["registry"]["metrics"], "name"),
            "refinements": observations(wire["refinements"]["metrics"], "id"),
        }

    def assert_exact(actual, expected):
        # Python equality alone would conflate false/0 and ints/floats.
        assert json.dumps(actual, sort_keys=True) == json.dumps(expected, sort_keys=True), (actual, expected)

    def native_package(source, label):
        source_yaml = source / "model.yaml"
        imported = tmp / f"{label}-author.json"
        imported.write_bytes(run(cue, "export", registry_contract, importer, source_yaml,
                                 "-l", "source:", "-e", "registry").stdout)
        model = tmp / f"{label}-author.cue"
        run(cue, "import", "-p", "registry", "-l", "registry:", imported, "-o", model)
        direct = run(cue, "export", registry_contract, importer, publication, source_yaml,
                     "-l", "source:", "-e", "resolvedRegistry").stdout
        reimport = run(cue, "export", registry_contract, publication, model,
                       "-e", "resolvedRegistry").stdout
        assert_exact(json.loads(direct), json.loads(reimport))
        output = tmp / f"{label}-native"
        run(root / "cue-native/package.sh", output, model, publication)
        return output, model

    pristine = stage("pristine", fixture.read_bytes())
    pristine_stock = tmp / "pristine-stock"
    stock_package(pristine, pristine_stock)
    pristine_native, pristine_model = native_package(pristine, "pristine")
    first = snapshot(read_yaml(pristine_stock / "resolved.yaml"))
    assert_exact(first, snapshot(read_yaml(pristine_native / "resolved.yaml")))
    original = {"nested": {"a": 1, "b": 2}, "enabled": True, "mode": "fast"}
    merged = {"nested": {"a": 1, "b": 99, "c": 3}, "enabled": True, "mode": "slow", "timeout": 500}
    assert_exact(first, {
        "metrics": {"base.metric": {"config": original}},
        "refinements": {"base.metric": {"config": original}, "refined.metric": {"config": merged}},
    })

    # Stock must actually open the CUE-produced wire as a dependency and
    # retain its resolved config while applying another native stock merge.
    for upstream in (pristine_stock, pristine_native):
        consumer = tmp / f"reader-{upstream.name}"
        consumer.mkdir()
        (consumer / "manifest.yaml").write_text(
            "file_format: definition_manifest/2.0\nschema_url: https://reader.example/config/1.0.0\n"
            f'dependencies:\n  - schema_url: {schema}\n    registry_path: "{upstream}"\n'
        )
        (consumer / "model.yaml").write_text("""
file_format: definition/2
metric_refinements:
  - id: reader.metric
    ref: refined.metric
    annotations:
      config:
        nested: {a: null, d: true}
""")
        downstream = tmp / f"{consumer.name}-package"
        stock_package(consumer, downstream)
        result = snapshot(read_yaml(downstream / "resolved.yaml"))["refinements"]["reader.metric"]
        assert_exact(result, {"config": {**merged, "nested": {"a": None, "b": 99, "c": 3, "d": True}}})

    missing = object()
    before = {"sub": {"boolean": True, "numerical": 2}, "array": [1, 2], "empty": {"kept": True}}
    exact_numbers = [0.1, 0.125, 3.5, 99999999.999999, -99999999.999999, 0.000001, -(2**63), 2**63-1, 2**64-1]
    exact_nested = {"literal-1e400": ['"1e400"', {"decimal": 0.125}]}
    after = {"sub": {"boolean": 0, "extra": 9007199254740993}, "array": [False, 0, 0.0, None],
             "exact_numbers": exact_numbers, "exact_nested": exact_nested,
             "empty": {}, "added": [True, {"deep": "value"}]}
    controls = [
        ("omitted", missing, missing, missing),
        ("inherit", before, missing, before),
        ("empty_from_absent", missing, {}, {}),
        ("empty_overlay", before, {}, before),
        ("nested", before, after, {"sub": {"boolean": 0, "numerical": 2, "extra": 9007199254740993},
                                  "array": [False, 0, 0.0, None], "empty": {"kept": True},
                                  "added": [True, {"deep": "value"}], "exact_numbers": exact_numbers,
                                  "exact_nested": exact_nested}),
        ("replace_root", before, [[], 3.5], [[], 3.5]),
        ("null", before, None, None),
        ("object_after_scalar", 12, {"restored": True}, {"restored": True}),
    ]
    def annotation(value):
        return {} if value is missing else {"config": value}
    def declared(record, value):
        return {**record, **({"annotations": annotation(value)} if value is not missing else {})}
    control_doc = {"file_format": "definition/2", "metrics": [], "metric_refinements": []}
    expected = {"metrics": {}, "refinements": {}}
    for label, base, patch, value in controls:
        name = f"test.{label}"
        ref = f"result.{label}"
        control_doc["metrics"].append(declared(dict(name=name, brief="Control.", stability="stable",
                                                    instrument="counter", unit="1"), base))
        control_doc["metric_refinements"].append(declared(dict(id=ref, ref=name, brief="Refinement."), patch))
        expected["metrics"][name] = annotation(base)
        expected["refinements"][name] = annotation(base)
        expected["refinements"][ref] = annotation(value)
    derived = stage("derived", json.dumps(control_doc).encode())
    derived_stock = tmp / "derived-stock"
    stock_package(derived, derived_stock)
    derived_native, derived_model = native_package(derived, "derived")
    assert_exact(snapshot(read_yaml(derived_stock / "resolved.yaml")), expected)
    assert_exact(snapshot(read_yaml(derived_native / "resolved.yaml")), expected)

    numeric_reader = tmp / "read-derived-native"
    numeric_reader.mkdir()
    (numeric_reader / "manifest.yaml").write_text(
        "file_format: definition_manifest/2.0\nschema_url: https://reader.example/nums/1.0.0\n"
        f'dependencies:\n  - schema_url: {schema}\n    registry_path: "{derived_native}"\n'
    )
    (numeric_reader / "model.yaml").write_text(
        "file_format: definition/2\nmetric_refinements:\n"
        "  - {id: reader.numerics, ref: result.nested, brief: Exact stock decode.}\n"
    )
    numeric_result = tmp / "read-derived-native-package"
    stock_package(numeric_reader, numeric_result)
    decoded = snapshot(read_yaml(numeric_result / "resolved.yaml"))["refinements"]["reader.numerics"]
    assert_exact(decoded, expected["refinements"]["result.nested"])

    # Evaluate the printable package directly, not merely a detached vet
    # assertion. A numeric error cannot yield a partial or rounded wire.
    for tag, numeral in (
        ("overflow", "1e400"),
        ("extra-digits", "1.234567890123456789"),
        ("precision-boundary", "0.12345600000000001"),
        ("integer-overmax", "18446744073709551616"),
        ("subnormal", "1e-320"),
        ("only-in-refinement", "1.234567890123456789"),
    ):
        bad = tmp / f"numeric-{tag}.cue"
        metric = ('registry: metrics: "app.bad": {brief: "Numeric annotation.", '
                  'instrument: "counter", unit: "1", stability: "stable"}')
        annotation = 'annotations: config: nested: [{amount: ' + numeral + '}]'
        if tag == "only-in-refinement":
            metric += '\nregistry: metric_refinements: "app.child": {ref: "app.bad", ' + annotation + '}'
        else:
            metric += '\nregistry: metrics: "app.bad": ' + annotation
        bad.write_text('package registry\n' + metric + '\n')
        blocked = run(cue, "export", registry_contract, module / "package.cue", publication,
                      bad, "-e", "publicationWire", check=False)
        assert blocked.returncode != 0 and not blocked.stdout
        assert b"annotations.config" in blocked.stderr and b"amount" in blocked.stderr, blocked.stderr
        refused = tmp / f"numeric-{tag}-package"
        blocked = run(module / "package.sh", refused, bad, publication, check=False)
        assert blocked.returncode != 0 and not blocked.stdout and not refused.exists()
        assert b"annotations.config" in blocked.stderr and b"amount" in blocked.stderr
        if executable := env.get("WEAVER_CLI"):
            native = Path(shutil.which(executable)).resolve(strict=True)
            blocked = run(native, "--quiet", "registry", "package", "--v2", "--skip-policies",
                          "--cue-file", bad, "--cue-file", publication,
                          "--resolved-registry-uri", "resolved.yaml", "-o", refused, check=False)
            assert blocked.returncode == 1 and not blocked.stdout and not refused.exists()
            assert b"annotations.config" in blocked.stderr and b"amount" in blocked.stderr

    # Stock allows arbitrary namespaces. Native qualification expands only
    # metric config, not an unrestricted annotation container.
    negative = stage("unknown-namespace", json.dumps({
        "file_format": "definition/2",
        "metrics": [{"name": "test.negative", "brief": "Unknown namespace control.",
                     "stability": "stable", "instrument": "counter", "unit": "1",
                     "annotations": {"unknown_config": {"enabled": True}}}],
    }).encode())
    stock_package(negative, tmp / "unknown-stock")
    rejected = run(cue, "export", registry_contract, importer, negative / "model.yaml",
                   "-l", "source:", "-e", "registry", check=False)
    assert rejected.returncode != 0 and not rejected.stdout and b"unknown_config" in rejected.stderr

    if exe := os.environ.get("WEAVER_CLI"):
        exe = Path(shutil.which(exe)).resolve(strict=True)
        for name, model, expected_ in (("pristine", pristine_model, first), ("derived", derived_model, expected)):
            output = tmp / f"{name}-cli"
            run(exe, "--quiet", "registry", "package", "--v2", "--skip-policies",
                "--cue-file", model, "--cue-file", publication,
                "--resolved-registry-uri", "resolved.yaml", "-o", output)
            assert_exact(snapshot(read_yaml(output / "resolved.yaml")), expected_)
print("Metric config: pristine and control annotations match pinned stock, and stock re-reads CUE wire.")
PY
