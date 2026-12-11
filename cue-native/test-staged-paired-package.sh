#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")"
exec python3 - <<'PY'
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
from tempfile import TemporaryDirectory

here = Path.cwd()
oracle = runpy.run_path("staged-dependency-payload-oracle.py")
cue = oracle["executable"](os.environ.get("CUE", "cue"))
stock = oracle["executable"](os.environ.get("WEAVER", "weaver"))
decode = lambda p: oracle["decode"](cue, p)
case = oracle["AUTHORED"]
root_source = oracle["SOURCE"] / case / "main/registry"
names = ("manifest.yaml", "resolved.yaml")
winner = "https://example.com/c/1.2.0"
assert oracle["file_sha"](stock) == oracle["LOCK"]["STOCK"]
assert subprocess.check_output([cue, "version"], text=True).splitlines()[0] == "cue version v0.17.1"


def publish(output, source, providers, failure=None, manifest=None, model=None):
    p = subprocess.run(
        [here / "package-staged-paired.sh", output, manifest or source / "registry_manifest.yaml",
         model or source / "semconv.yaml", *providers],
        capture_output=True, timeout=30, env={**os.environ, "CUE": str(cue)},
    )
    assert not p.stdout, p
    if failure:
        assert p.returncode != 0 and failure.encode() in p.stderr, p
    else:
        assert p.returncode == 0 and not p.stderr and set(x.name for x in output.iterdir()) == set(names), p


def facts(stock_output, native, reversed_inputs, share):
    for name in names:
        expected = decode(stock_output / name)
        assert decode(native / name) == expected, (name, expected, decode(native / name))
        assert (native / name).read_bytes() == (reversed_inputs / name).read_bytes()
    wire = decode(native / "resolved.yaml")
    assert wire["registry"]["attributes"] == []
    assert wire["dependencies"] == ["https://example.com/a/0.1.0", "https://example.com/b/0.1.0", winner]
    metric, = wire["registry"]["metrics"]
    span, = wire["registry"]["spans"]
    metric_alias, = wire["refinements"]["metrics"]
    span_alias, = wire["refinements"]["spans"]
    assert metric_alias == {**metric, "id": metric["name"]}
    assert span_alias == {**span, "id": span["type"]}
    for row in [metric, span, metric_alias, span_alias, *wire["attribute_catalog"]]:
        assert wire["dependencies"][row["provenance"]["source"]] == winner
    if share:
        attr, = wire["attribute_catalog"]
        assert attr["key"] == "c.attr1"
        assert metric["attributes"] == [{"base": 0, "requirement_level": "recommended"}]
        assert span["attributes"] == [{"base": 0, "requirement_level": "required"}]
        assert metric["requirement_level"] == "opt_in" and "requirement_level" not in span


def readback(work, source, oracle_package, native_package, providers):
    downstream = work / "downstream"
    downstream.mkdir()
    shutil.copyfile(source / "semconv.yaml", downstream / "imports.yaml")
    (downstream / "manifest.yaml").write_text(
        "file_format: definition_manifest/2.0\n"
        "schema_url: https://example.com/expanded/1.0.0\n"
        "dependencies:\n  - schema_url: https://example.com/main/0.1.0\n"
    )
    outputs = []
    for label, imported in (("oracle", oracle_package), ("native", native_package)):
        cfg = work / f"{label}.toml"
        override = {"https://example.com/main/0.1.0": imported}
        for path in providers:
            override[decode(path / "manifest.yaml")["schema_url"]] = path
        cfg.write_text("[resolve.schema_url_overrides]\n" +
                       "".join(f'"{url}" = {json.dumps(str(path))}\n' for url, path in override.items()))
        out = work / f"read-{label}"
        got = subprocess.run(
            [stock, "--quiet", "--config", cfg, "registry", "package", "--v2", "--skip-policies",
             "-r", downstream, "-o", out, "--resolved-registry-uri", "resolved.yaml"],
            capture_output=True, timeout=30,
        )
        assert got.returncode == 0, got
        outputs.append(tuple(decode(out / k) for k in names))
    assert outputs[0] == outputs[1]


with TemporaryDirectory(prefix="weaver-staged-paired-") as tmp:
    work = Path(tmp)
    original = work / "original"
    subprocess.run([here / "test-staged-dependency-payload.sh", "--stock-only", "--evidence", original],
                   check=True, timeout=60, env={**os.environ, "CUE": str(cue), "WEAVER": str(stock)})
    pristine = original / case
    directories = oracle["PROVIDERS"][case]
    pristine_providers = [pristine / "providers" / p for p in directories]
    publish(work / "pristine-native", root_source, pristine_providers)
    publish(work / "pristine-inverted", root_source, pristine_providers[::-1])
    facts(pristine / "stock/package", work / "pristine-native", work / "pristine-inverted", False)

    # Derived provider variant: both signals really reference the same
    # updated leaf-owned attribute, with different binding requirements.
    fixture = work / "data" / case
    shutil.copytree(oracle["SOURCE"] / case, fixture)
    shared = fixture / "registry_c_v1_2/semconv.yaml"
    original_leaf = shared.read_text()
    assert original_leaf.count("    unit:") == original_leaf.count("ref: c.attr2") == 1
    shared.write_text(original_leaf.replace("    unit:", "    requirement_level: opt_in\n    unit:")
                      .replace("      - ref: c.attr2", "      - {ref: c.attr1, requirement_level: required}"))
    (work / "weaver.toml").touch()
    pack = oracle["independently_package"]
    providers = [work / p for p in directories]
    for path, dest in zip(directories, providers, strict=True):
        pack(stock, cue, work, case, path, dest)
    expected = work / "stock"
    pack(stock, cue, work, case, "main/registry", expected)
    source = fixture / "main/registry"
    target = work / "native"
    repeat = work / "reordered"
    publish(target, source, providers)
    publish(repeat, source, providers[::-1])
    facts(expected, target, repeat, True)
    readback(work, source, expected, target, providers)

    keep = {name: ((target / name).read_bytes(), (target / name).stat().st_ino,
                   (target / name).stat().st_mtime_ns) for name in names}
    refuse = work / "refusal"
    malformed = work / "extra.yaml"
    malformed.write_bytes((source / "semconv.yaml").read_bytes() + b"\nattributes: []\n")
    publish(refuse, source, providers, model=malformed, failure="field not allowed")
    malformed.write_bytes((source / "semconv.yaml").read_bytes().replace(b"c.metric.1", b"c.*"))
    publish(refuse, source, providers, model=malformed, failure="invalid value")
    publish(refuse, source, providers, manifest=expected / "manifest.yaml", failure="file_format")

    forge = work / "forged-winner"
    shutil.copytree(providers[-1], forge)
    forged_wire = decode(forge / "resolved.yaml")
    alias, = forged_wire["refinements"]["metrics"]
    alias["requirement_level"] = "recommended"
    (forge / "resolved.yaml").write_text(json.dumps(forged_wire))
    invalid_providers = [*providers[:-1], forge]
    publish(refuse, source, invalid_providers, failure="staged same-ID metric refinement differs")
    publish(target, source, invalid_providers, failure="Output already exists")
    forged_wire["registry"]["metrics"].clear()
    (forge / "resolved.yaml").write_text(json.dumps(forged_wire))
    publish(refuse, source, invalid_providers, failure="selected staged owner has no unique symbol")
    assert not refuse.exists()
    assert not list(work.glob(".weaver-cue.*"))
    for name, (contents, inode, modified) in keep.items():
        p = target / name
        assert (p.read_bytes(), p.stat().st_ino, p.stat().st_mtime_ns) == (contents, inode, modified)
    if binary := os.getenv("WEAVER_CLI"):
        candidate = oracle["executable"](binary)
        request = work / "paired-request.json"
        plan = {
            "root_manifest": str((source / "registry_manifest.yaml").relative_to(work)),
            "root_definition": str((source / "semconv.yaml").relative_to(work)),
            "providers": [
                {"manifest": str((pkg / names[0]).relative_to(work)),
                 "wire": str((pkg / names[1]).relative_to(work))}
                for pkg in providers
            ],
        }

        def host(output, spec=plan, error=None, extra=(), skip=True):
            request.write_text(json.dumps(spec), encoding="utf-8")
            args = [
                candidate, "--quiet", "--config", "weaver.toml", "registry", "package",
                "--v2", "--diagnostic-format", "json", "--staged-paired-request", request,
                "--resolved-registry-uri", "resolved.yaml", "-o", output, *extra,
            ]
            if skip:
                args.append("--skip-policies")
            got = subprocess.run(args, cwd=work, capture_output=True, timeout=40)
            assert not got.stdout, got
            if error:
                assert got.returncode != 0 and error.encode() in got.stderr, got
            else:
                assert got.returncode == 0 and not got.stderr, got

        host_out, host_reordered = work / "host", work / "host-reordered"
        host(host_out)
        host(host_reordered, {**plan, "providers": list(reversed(plan["providers"]))})
        facts(expected, host_out, host_reordered, True)
        keep_host = {n: ((host_out / n).read_bytes(), (host_out / n).stat().st_mtime_ns) for n in names}
        host(refuse, error="requires --skip-policies", skip=False)
        for option in ("--staged-metric-request", "--staged-span-request"):
            host(refuse, error="cannot be used with", extra=(option, request))
        host(refuse, error="cannot be used with", extra=("--cue-v1-directory", "-r", source))
        host(refuse, error="array of length 4", spec={**plan, "providers": plan["providers"][:-1]})
        duplicate = work / "duplicate.yaml"
        duplicate.write_bytes((source / "semconv.yaml").read_bytes() + b"\nfile_format: definition/2\n")
        host(refuse, error="duplicate", spec={**plan, "root_definition": duplicate.name})
        malformed.write_bytes((source / "semconv.yaml").read_bytes() + b"\nattributes: []\n")
        host(refuse, error="field not allowed", spec={**plan, "root_definition": malformed.name})
        missing_plan = {**plan, "providers": [*plan["providers"][:-1],
            {**plan["providers"][-1], "wire": str((forge / names[1]).relative_to(work))}]}
        host(refuse, error="selected staged owner has no unique symbol", spec=missing_plan)
        host(host_out, error="Failed to write output file")
        assert not refuse.exists()
        assert {n: ((host_out / n).read_bytes(), (host_out / n).stat().st_mtime_ns)
                for n in names} == keep_host
print("One staged diamond packages a stock-exact metric and span with shared catalog ownership.")
PY
