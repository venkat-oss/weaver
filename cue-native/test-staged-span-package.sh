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
require = oracle["require"]
decode = lambda path: oracle["decode"](cue, path)
require(oracle["file_sha"](stock) == oracle["LOCK"]["STOCK"], "not pinned stock")
require(subprocess.check_output([cue, "version"], text=True).splitlines()[0] == "cue version v0.17.1",
        "not pinned CUE")
case = oracle["AUTHORED"]
urls = ["https://example.com/" + p for p in ("a/0.1.0", "b/0.1.0", "c/1.1.0", "c/1.2.0")]
span_id = "c.moving.span"

with TemporaryDirectory(prefix="weaver-staged-span-package-") as tmp:
    work = Path(tmp)
    (work / "weaver.toml").touch()
    fixture = work / "data" / case
    shutil.copytree(oracle["SOURCE"] / case, fixture)

    def append(rel, data):
        with (fixture / rel / "semconv.yaml").open("a", encoding="utf-8") as stream:
            stream.write(data + "\n")

    append("registry_a", "  spans:\n    - c.moving.span")
    append("registry_c_v1_1", """\nspans:
  - type: c.moving.span
    kind: client
    brief: Old offered span
    stability: stable
    name: {note: "old"}
    attributes:
      - {ref: c.attr1, requirement_level: required}""")
    append("registry_c_v1_2", """  - type: c.moving.span
    kind: client
    brief: Winner after compatible update
    stability: stable
    name: {note: "selected"}
    requirement_level: opt_in
    attributes:
      - {ref: c.attr2, sampling_relevant: true}
      - {ref: c.attr1, requirement_level: required}""")
    authored = fixture / "main/registry"
    manifest, definition = authored / "registry_manifest.yaml", authored / "semconv.yaml"
    definition.write_text("file_format: definition/2\nimports:\n  spans:\n    - c.moving.span\n")
    pack = oracle["independently_package"]
    provider_paths = [work / p for p in oracle["PROVIDERS"][case]]
    providers = [pack(stock, cue, work, case, source, dest)[1]
                 for source, dest in zip(oracle["PROVIDERS"][case], provider_paths, strict=True)]
    stock_package = work / "stock-root"
    pack(stock, cue, work, case, "main/registry", stock_package)
    native, refusal = work / "native-root", work / "refusal"

    def publish(target, root_manifest=manifest, model=definition, packages=provider_paths, error=None):
        out = subprocess.run([here / "package-staged-span.sh", target, root_manifest, model, *packages],
                             cwd=work, capture_output=True, timeout=40, env={**os.environ, "CUE": str(cue)})
        require(not out.stdout, str(out))
        if error:
            require(out.returncode != 0 and error.encode() in out.stderr, str(out))
        else:
            require(out.returncode == 0 and not out.stderr, str(out))

    publish(native)
    reordered = work / "native-reordered"
    publish(reordered, packages=provider_paths[::-1])
    expected_files = ("manifest.yaml", "resolved.yaml")
    assert {p.name for p in native.iterdir()} == set(expected_files)
    for name in expected_files:
        assert decode(native / name) == decode(stock_package / name), name
        assert (native / name).read_bytes() == (reordered / name).read_bytes(), name
    wire = decode(native / "resolved.yaml")
    selected, = wire["registry"]["spans"]
    alias, = wire["refinements"]["spans"]
    assert alias == {**selected, "id": span_id}
    assert selected["brief"] == "Winner after compatible update" and selected["requirement_level"] == "opt_in"
    assert wire["dependencies"] == [*urls[:2], urls[3]]
    assert wire["registry"]["attributes"] == []
    for row in [selected, alias, *wire["attribute_catalog"]]:
        assert wire["dependencies"][row["provenance"]["source"]] == urls[3]

    # Downstream stock consumes each emitted root via exact local overrides.
    next_source = work / "downstream"
    next_source.mkdir()
    (next_source / "imports.yaml").write_bytes(definition.read_bytes())
    (next_source / "manifest.yaml").write_text(
        "file_format: definition_manifest/2.0\n"
        "schema_url: https://example.com/expanded/1.0.0\n"
        "dependencies:\n  - schema_url: https://example.com/main/0.1.0\n"
    )
    downstream = []
    for label, imported in (("native", native), ("stock", stock_package)):
        cfg = work / f"{label}.toml"
        override = {"https://example.com/main/0.1.0": imported, **dict(zip(urls, provider_paths, strict=True))}
        cfg.write_text("[resolve.schema_url_overrides]\n" +
                       "".join(f'"{url}" = {json.dumps(str(path))}\n' for url, path in override.items()))
        target = work / f"read-{label}"
        got = subprocess.run(
            [stock, "--quiet", "--config", cfg, "registry", "package", "--v2", "--skip-policies",
             "-r", next_source, "-o", target, "--resolved-registry-uri", "resolved.yaml"],
            cwd=work, capture_output=True, timeout=30,
        )
        assert got.returncode == 0, got
        downstream.append(tuple(decode(target / k) for k in expected_files))
    assert downstream[0] == downstream[1]

    absent = work / "absent.yaml"
    absent.write_text("file_format: definition/2\nimports:\n  spans: ['c.*']\n")
    publish(refusal, model=absent, error="invalid value")
    publish(refusal, root_manifest=stock_package / "manifest.yaml", error="file_format")
    extra = work / "extra.yaml"
    extra.write_bytes(definition.read_bytes() + b"\nattributes: []\n")
    publish(refusal, model=extra, error="field not allowed")
    forged = work / "forged"
    shutil.copytree(provider_paths[-1], forged)
    changed = providers[-1]
    winner, = [row for row in changed["refinements"]["spans"] if row["id"] == span_id]
    orig_order = list(winner["attributes"])
    winner["attributes"].reverse()
    (forged / "resolved.yaml").write_text(json.dumps(changed))
    publish(refusal, packages=[*provider_paths[:3], forged], error="staged same-ID span refinement differs")
    publish(native, packages=[*provider_paths[:3], forged], error="Output already exists")

    # Physical order belongs to the wire snapshot, not to the sorted
    # canonical attribute map. If both verified rows report this ordering,
    # preserve that exact order when allocating new physical indices.
    base, = [row for row in changed["registry"]["spans"] if row["type"] == span_id]
    base["attributes"].reverse()
    assert winner["attributes"] == base["attributes"] != orig_order
    (forged / "resolved.yaml").write_text(json.dumps(changed))
    changed_target = work / "provided-order"
    publish(changed_target, packages=[*provider_paths[:3], forged])
    ordered = decode(changed_target / "resolved.yaml")
    ordered_span, = ordered["registry"]["spans"]
    keys = lambda catalog, uses: [catalog[ref["base"]]["key"] for ref in uses]
    assert keys(changed["attribute_catalog"], base["attributes"]) == keys(
        ordered["attribute_catalog"], ordered_span["attributes"])
    assert keys(wire["attribute_catalog"], selected["attributes"]) != keys(
        ordered["attribute_catalog"], ordered_span["attributes"])

    changed["registry"]["spans"].remove(base)
    (forged / "resolved.yaml").write_text(json.dumps(changed))
    publish(refusal, packages=[*provider_paths[:3], forged], error="selected staged owner has no unique symbol")
    assert not refusal.exists()
    assert all((native / k).read_bytes() == (reordered / k).read_bytes() for k in expected_files)
    assert not list(work.glob(".weaver-cue.*"))


    if binary := os.environ.get("WEAVER_CLI"):
        candidate = oracle["executable"](binary)
        request = work / "span-request.json"
        plan = {
            "root_manifest": str(manifest.relative_to(work)),
            "root_definition": str(definition.relative_to(work)),
            "providers": [
                {"manifest": str((pair / "manifest.yaml").relative_to(work)),
                 "wire": str((pair / "resolved.yaml").relative_to(work))}
                for pair in provider_paths
            ],
        }

        def host(target, data=plan, error=None, skip=True, uri="resolved.yaml", extra_args=()):
            request.write_text(json.dumps(data), encoding="utf-8")
            cmd = [
                candidate, "--quiet", "--config", "weaver.toml", "registry", "package",
                "--v2", "--diagnostic-format", "json", "--staged-span-request", request,
                "--resolved-registry-uri", uri, "-o", target, *extra_args,
            ]
            if skip:
                cmd.append("--skip-policies")
            got = subprocess.run(cmd, cwd=work, capture_output=True, timeout=40)
            assert not got.stdout, got
            if error:
                assert got.returncode != 0 and error.encode() in got.stderr, got
            else:
                assert got.returncode == 0 and not got.stderr, got

        host_out = work / "host-root"
        host(host_out, uri="custom.yaml")
        assert {p.name for p in host_out.iterdir()} == set(expected_files)
        expected_manifest = {**decode(stock_package / "manifest.yaml"), "resolved_registry_uri": "custom.yaml"}
        assert decode(host_out / "manifest.yaml") == expected_manifest
        assert decode(host_out / "resolved.yaml") == decode(stock_package / "resolved.yaml")
        before = {k: (host_out / k).read_bytes() for k in expected_files}
        host(refusal, skip=False, error="requires --skip-policies")
        host(refusal, extra_args=("--staged-metric-request", request), error="cannot be used with")
        host(refusal, data={**plan, "providers": plan["providers"][:-1]}, error="array of length 4")
        host(refusal, data={**plan, "root_definition": extra.name}, error="field not allowed")

        duplicate = work / "duplicate.yaml"
        duplicate.write_bytes(definition.read_bytes() + b"\nfile_format: definition/2\n")
        host(refusal, data={**plan, "root_definition": duplicate.name}, error="duplicate")
        via_alias = work / "symlink"
        via_alias.symlink_to(provider_paths[0], target_is_directory=True)
        bad_providers = [{**plan["providers"][0], "wire": "symlink/resolved.yaml"}, *plan["providers"][1:]]
        host(refusal, data={**plan, "providers": bad_providers}, error="without symlinks")
        missing_selected = [*plan["providers"][:-1], {**plan["providers"][-1], "wire": "forged/resolved.yaml"}]
        host(refusal, data={**plan, "providers": missing_selected}, error="selected staged owner has no unique symbol")
        host(host_out, error="Failed to write output file")
        assert not refusal.exists()
        assert {k: (host_out / k).read_bytes() for k in expected_files} == before

print("Staged span publication and stock downstream readback verify exact owner, requirement and binding order.")
PY
