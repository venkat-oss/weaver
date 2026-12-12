#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")"
exec python3 - <<'PY'
import copy
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
from tempfile import TemporaryDirectory

here = Path.cwd()
oracle = runpy.run_path("staged-dependency-payload-oracle.py")
stock = oracle["executable"](os.environ.get("WEAVER", "weaver"))
cue = oracle["executable"](os.environ.get("CUE", "cue"))
assert oracle["file_sha"](stock) == oracle["LOCK"]["STOCK"]
assert subprocess.check_output([cue, "version"], text=True).splitlines()[0] == "cue version v0.18.0"
decode = lambda path: oracle["decode"](cue, path)
urls = {name: f"https://example.test/{name}/1.0.0" for name in ("metric", "span", "root", "downstream")}
metric_input = """attributes:
  - key: lab.id
    type: string
    stability: stable
    brief: Metric identifier.
    examples: ["a"]
metrics:
  - name: lab.request
    instrument: counter
    unit: "1"
    stability: stable
    brief: Required metric branch.
    attributes: [{ref: lab.id, requirement_level: recommended}]
  - name: lab.other
    instrument: counter
    unit: "1"
    stability: stable
    brief: Second metric wildcard match.
    requirement_level: opt_in
    attributes: [{ref: lab.id, requirement_level: required}]
  - name: lab.hidden
    instrument: counter
    unit: "1"
    stability: stable
    brief: Excluded metric.
    annotations: {dependency_resolution: {exclude: true}}
"""
span_input = """attributes:
  - key: lab.id
    type: int
    stability: stable
    brief: Span identifier.
    examples: [9007199254740993]
spans:
  - type: lab.request
    kind: client
    name: {note: Request.}
    stability: stable
    brief: Exact span branch.
    attributes: [{ref: lab.id, requirement_level: required, sampling_relevant: true}]
"""
root_imports = """imports:
  metrics: [lab.*, lab.request, lab.hidden]
  spans: [lab.request, lab.missing]
"""
files = ("manifest.yaml", "resolved.yaml")
expected_warning = [
    {"UnmatchedImport": {"pattern": "lab.hidden", "signal": "metrics"}},
    {"UnmatchedImport": {"pattern": "lab.missing", "signal": "spans"}},
]


def canonical_indices(raw):
    """Allow only a bijection of physical catalog IDs; preserve every field."""
    result = copy.deepcopy(raw)
    catalog = raw["attribute_catalog"]
    keys = [json.dumps(row, sort_keys=True) for row in catalog]
    assert len(set(keys)) == len(keys) == 2
    indices = sorted(range(len(catalog)), key=lambda i: keys[i])
    remap = {old: new for new, old in enumerate(indices)}
    result["attribute_catalog"] = [catalog[i] for i in indices]
    assert not result["registry"]["attributes"]
    visited = set()
    for section in ("registry", "refinements"):
        for kind, rows in result[section].items():
            if kind not in ("metrics", "spans"):
                assert not rows, (section, kind)
                continue
            for row in rows:
                source = row["provenance"]["source"]
                assert type(source) is int and 0 <= source < len(result["dependencies"])
                assert "links" not in row and "entity_associations" not in row
                for use in row["attributes"]:
                    i = use["base"]
                    assert type(i) is int and i in remap
                    assert source == catalog[i]["provenance"]["source"]
                    visited.add(i)
                    use["base"] = remap[i]
    assert visited == set(remap)
    return result


with TemporaryDirectory(prefix="weaver-staged-base-selectors-") as temp:
    work = Path(temp)
    (work / "weaver.toml").touch()

    def source(name, text):
        directory = work / name
        directory.mkdir()
        (directory / "manifest.yaml").write_text(
            f"file_format: definition_manifest/2.0\nschema_url: {urls[name]}\n")
        (directory / "model.yaml").write_text("file_format: definition/2\n" + text)
        return directory

    def package(input_dir, output, cfg="weaver.toml"):
        got = subprocess.run(
            [stock, "--quiet", "--config", cfg, "registry", "package", "--v2", "--skip-policies",
             "--diagnostic-format", "json", "-r", input_dir, "-o", output, "--resolved-registry-uri", "resolved.yaml"],
            cwd=work, capture_output=True, timeout=25)
        assert not got.stdout, got
        return got

    source("metric", metric_input)
    source("span", span_input)
    root = source("root", root_imports)
    pair_dirs = [work / "published-metric", work / "published-span"]
    for name, path in zip(("metric", "span"), pair_dirs, strict=True):
        got = package(work / name, path)
        assert got.returncode == 0, got
    excluded, = [row for row in decode(pair_dirs[0] / "resolved.yaml")["registry"]["metrics"]
                 if row["name"] == "lab.hidden"]
    assert excluded["annotations"]["dependency_resolution"]["exclude"] is True
    base_manifest = (root / "manifest.yaml").read_text()

    def publish(output, pairs=pair_dirs, definition=root / "model.yaml", failure=None):
        got = subprocess.run(
            [here / "package-staged-base-selectors.sh", output, root / "manifest.yaml", definition, *pairs],
            cwd=work, env={**os.environ, "CUE": str(cue)}, capture_output=True, timeout=25)
        assert not got.stdout, got
        if failure:
            assert got.returncode != 0 and failure in got.stderr.decode(), got
            return None
        assert got.returncode == 0 and {p.name for p in output.iterdir()} == set(files), got
        return json.loads(got.stderr) if got.stderr else []

    candidate = os.getenv("WEAVER_CLI")
    request = work / "selector.json"

    def cli(output, pairs=pair_dirs, definition=root / "model.yaml", *,
            failure=None, skip=True, v2=True, uri="resolved.yaml"):
        request.write_text(json.dumps({
            "root_manifest": str((root / "manifest.yaml").relative_to(work)),
            "root_definition": str(definition.relative_to(work)),
            "providers": [{k: str((pair / n).relative_to(work))
                           for k, n in (("manifest", "manifest.yaml"), ("wire", "resolved.yaml"))}
                          for pair in pairs],
        }))
        cmd = [candidate, "--quiet", "--config", "weaver.toml", "registry", "package",
               "--diagnostic-format", "json", "--staged-base-selectors-request", request,
               "--resolved-registry-uri", uri, "-o", output]
        if v2:
            cmd.append("--v2")
        if skip:
            cmd.append("--skip-policies")
        got = subprocess.run(cmd, cwd=work, env={**os.environ, "PATH": str(cue.parent) + os.pathsep + os.environ["PATH"]},
                             capture_output=True, timeout=25)
        assert not got.stdout, got
        if failure:
            assert got.returncode != 0 and failure in got.stderr.decode(), got
            return None
        assert got.returncode == 0 and {p.name for p in output.iterdir()} == set(files), got
        return json.loads(got.stderr)

    results = {}
    for lane, names in (("forward", ["metric", "span"]), ("reverse", ["span", "metric"])):
        (root / "manifest.yaml").write_text(base_manifest + "dependencies:\n" + "".join(
            f"  - schema_url: {urls[name]}\n    registry_path: {name}\n" for name in names))
        expected, native = (work / (name + "-" + lane) for name in ("stock", "native"))
        got = package(root, expected)
        assert got.returncode == 0, got
        stock_warnings = [row["error"] for row in json.loads(got.stderr) if "UnmatchedImport" in row["error"]]
        assert publish(native, pair_dirs if lane == "forward" else pair_dirs[::-1]) == stock_warnings == expected_warning
        if candidate:
            cli_output = work / ("cli-" + lane)
            warnings = cli(cli_output, pair_dirs if lane == "forward" else pair_dirs[::-1])
            assert warnings == [row for row in json.loads(got.stderr) if "UnmatchedImport" in row["error"]]
            assert {n: decode(cli_output / n) for n in files} == {n: decode(native / n) for n in files}
        assert decode(native / "manifest.yaml") == decode(expected / "manifest.yaml")
        assert decode(native / "manifest.yaml")["dependencies"] == [{"schema_url": urls[k]} for k in names]
        wire = decode(native / "resolved.yaml")
        assert canonical_indices(wire) == canonical_indices(decode(expected / "resolved.yaml"))
        assert [m["name"] for m in wire["registry"]["metrics"]] == ["lab.other", "lab.request"]
        selected_span, = wire["registry"]["spans"]
        assert selected_span["type"] == "lab.request" and selected_span["attributes"][0]["sampling_relevant"] is True
        assert wire["registry"]["metrics"][0]["requirement_level"] == "opt_in"
        assert "requirement_level" not in wire["registry"]["metrics"][1] and "requirement_level" not in selected_span
        assert [(a["key"], a["type"], a["examples"], wire["dependencies"][a["provenance"]["source"]])
                for a in sorted(wire["attribute_catalog"], key=lambda row: row["type"])] == [
                    ("lab.id", "int", [9007199254740993], urls["span"]),
                    ("lab.id", "string", ["a"], urls["metric"])]
        for kind in ("metrics", "spans"):
            id_field = "name" if kind == "metrics" else "type"
            assert wire["refinements"][kind] == [{**row, "id": row[id_field]} for row in wire["registry"][kind]]
        results[lane] = (expected, native)
    assert (results["forward"][1] / "resolved.yaml").read_bytes() == (results["reverse"][1] / "resolved.yaml").read_bytes()

    # The downstream stock consumer knows only root and exact provider
    # overrides, and must produce the same fully decoded result.
    downstream = source("downstream", "imports: {metrics: [lab.*], spans: [lab.request]}\n")
    with (downstream / "manifest.yaml").open("a") as file:
        file.write(f"dependencies:\n  - schema_url: {urls['root']}\n")
    outputs = []
    for index, imported in enumerate(results["forward"]):
        cfg = work / f"readback-{index}.toml"
        mapping = {urls["root"]: imported, **dict(zip((urls["metric"], urls["span"]), pair_dirs, strict=True))}
        cfg.write_text("[resolve.schema_url_overrides]\n" +
                       "".join(f'"{url}" = {json.dumps(str(path))}\n' for url, path in mapping.items()))
        target = work / f"readback-{index}"
        got = package(downstream, target, cfg)
        assert got.returncode == 0, got
        outputs.append((decode(target / "manifest.yaml"), canonical_indices(decode(target / "resolved.yaml"))))
    assert outputs[0] == outputs[1]

    forbidden = work / "refusal"
    existing = results["forward"][1]
    before = {p.name: (p.read_bytes(), p.stat().st_ino, p.stat().st_mtime_ns) for p in existing.iterdir()}
    publish(forbidden, (work / "absent-owner", pair_dirs[1]), failure="Expected real package directory")
    older = work / "old-version"
    shutil.copytree(pair_dirs[0], older)
    for name in files:
        p = older / name
        data = decode(p)
        data["schema_url"] = "https://example.test/metric/0.9.0"
        p.write_text(json.dumps(data))
    publish(forbidden, (older, pair_dirs[1]), failure="require the exact authored provider set")
    publish(existing, (older, pair_dirs[1]), failure="Output already exists")
    unsupported = work / "unsupported.yaml"
    unsupported.write_text("file_format: definition/2\nimports: {metrics: ['lab.?'], spans: [lab.request]}\n")
    publish(forbidden, definition=unsupported, failure="invalid value")
    forged = work / "forged-alias"
    shutil.copytree(pair_dirs[1], forged)
    forged_wire = decode(forged / "resolved.yaml")
    forged_wire["refinements"]["spans"][0]["brief"] = "Forged same-ID span alias."
    (forged / "resolved.yaml").write_text(json.dumps(forged_wire))
    publish(forbidden, (pair_dirs[0], forged), failure="staged same-ID span refinement differs from base")
    # An otherwise intact alias cannot hide itself from dependency reads.
    forged_wire = decode(pair_dirs[1] / "resolved.yaml")
    forged_wire["refinements"]["spans"][0]["annotations"] = {"dependency_resolution": {"exclude": True}}
    (forged / "resolved.yaml").write_text(json.dumps(forged_wire))
    publish(forbidden, (pair_dirs[0], forged), failure="aliasView.payload.annotations.dependency_resolution: field not allowed")
    if candidate:
        accepted = work / "cli-reverse"
        before_cli = {p.name: (p.read_bytes(), p.stat().st_ino, p.stat().st_mtime_ns) for p in accepted.iterdir()}
        cli(forbidden, (older, pair_dirs[1]), failure="require the exact authored provider set")
        cli(forbidden, (pair_dirs[0], forged), failure="aliasView.payload.annotations.dependency_resolution: field not allowed")
        cli(forbidden, definition=unsupported, failure="invalid value")
        cli(forbidden, pairs=pair_dirs[:1], failure="array of length 2")
        cli(forbidden, skip=False, failure="requires --skip-policies")
        cli(forbidden, v2=False, failure="V2")
        duplicate = work / "duplicate.yaml"
        duplicate.write_bytes((root / "model.yaml").read_bytes() + b"\nfile_format: definition/2\n")
        cli(forbidden, definition=duplicate, failure="duplicate")
        cli(accepted, failure="Failed to write output file")
        assert before_cli == {p.name: (p.read_bytes(), p.stat().st_ino, p.stat().st_mtime_ns) for p in accepted.iterdir()}
        alternate = work / "cli-uri"
        cli(alternate, uri="alternate.yaml")
        assert decode(alternate / "manifest.yaml")["resolved_registry_uri"] == "alternate.yaml"
        assert decode(alternate / "resolved.yaml") == decode(accepted / "resolved.yaml")

    assert not forbidden.exists() and not list(work.glob(".weaver-cue.*"))
    assert before == {p.name: (p.read_bytes(), p.stat().st_ino, p.stat().st_mtime_ns) for p in existing.iterdir()}

    # Metrics-only exact staged publication uses the existing two direct
    # leaves and the same physical owner/catalog proof, with no span imports.
    urls["peer"] = "https://example.test/metric-peer/1.0.0"
    peer = source("peer", """attributes:
  - key: lab.id
    type: int
    stability: stable
    brief: Peer metric identifier.
    examples: [9007199254740993]
metrics:
  - name: lab.peer
    instrument: counter
    unit: "1"
    stability: stable
    brief: Peer requests.
    requirement_level: recommended
    attributes: [{ref: lab.id, requirement_level: required}]
""")
    peer_pair = work / "published-peer"
    assert package(peer, peer_pair).returncode == 0
    exact_pairs = [pair_dirs[0], peer_pair]
    (root / "manifest.yaml").write_text(base_manifest + "dependencies:\n" + "".join(
        f"  - schema_url: {urls[name]}\n    registry_path: {name}\n" for name in ("metric", "peer")))
    (root / "model.yaml").write_text("file_format: definition/2\nimports: {metrics: [lab.request, lab.peer, lab.hidden]}\n")
    exact_stock, exact_native = work / "metrics-only-stock", work / "metrics-only-native"
    got = package(root, exact_stock)
    assert got.returncode == 0, got
    stock_scope = [row for row in json.loads(got.stderr) if "UnmatchedImport" in row["error"]]
    assert publish(exact_native, exact_pairs) == [row["error"] for row in stock_scope] == expected_warning[:1]
    assert decode(exact_native / "manifest.yaml") == decode(exact_stock / "manifest.yaml")
    native_wire = decode(exact_native / "resolved.yaml")
    assert canonical_indices(native_wire) == canonical_indices(decode(exact_stock / "resolved.yaml"))
    assert [m["name"] for m in native_wire["registry"]["metrics"]] == ["lab.peer", "lab.request"]
    assert native_wire["registry"]["spans"] == []
    if candidate:
        exact_cli = work / "metrics-only-cli"
        assert cli(exact_cli, exact_pairs) == stock_scope
        assert {n: decode(exact_cli / n) for n in files} == {n: decode(exact_native / n) for n in files}

    # Omitted and explicit recommended resolve to the same default, but
    # are not the same stock wire requirement and cannot prove a base alias.
    for index, (name, advertises) in enumerate((("lab.request", True), ("lab.peer", False))):
        forged_requirement = work / f"metrics-only-forged-requirement-{index}"
        shutil.copytree(exact_pairs[index], forged_requirement)
        wire_with_alias = decode(forged_requirement / "resolved.yaml")
        base_row, = [row for row in wire_with_alias["registry"]["metrics"] if row["name"] == name]
        alias_row, = [row for row in wire_with_alias["refinements"]["metrics"] if row["id"] == name]
        assert ("requirement_level" in base_row) is not advertises
        assert ("requirement_level" in alias_row) is not advertises
        if advertises:
            alias_row["requirement_level"] = "recommended"
        else:
            assert alias_row.pop("requirement_level") == "recommended"
        (forged_requirement / "resolved.yaml").write_text(json.dumps(wire_with_alias))
        crossed_requirements = list(exact_pairs)
        crossed_requirements[index] = forged_requirement
        publish(forbidden, crossed_requirements, failure="staged same-ID metric refinement differs from base")
        if candidate:
            cli(forbidden, crossed_requirements, failure="staged same-ID metric refinement differs from base")
        assert not forbidden.exists()

    exact_wildcard = work / "metrics-only-wildcard.yaml"
    exact_wildcard.write_text("file_format: definition/2\nimports: {metrics: ['lab.*']}\n")
    publish(forbidden, exact_pairs, definition=exact_wildcard, failure="metric_only_exact")
    if candidate:
        cli(forbidden, exact_pairs, definition=exact_wildcard, failure="metric_only_exact")

    # Both leaves are valid when packaged independently but their same metric
    # name must not provide ambiguous authority for a staged output.
    prior = (peer / "model.yaml").read_text()
    (peer / "model.yaml").write_text(prior.replace("lab.peer", "lab.request"))
    rival = work / "published-peer-rival"
    assert package(peer, rival).returncode == 0
    publish(forbidden, [pair_dirs[0], rival], failure="staged symbol has distinct rival owners")
    if candidate:
        cli(forbidden, [pair_dirs[0], rival], failure="staged symbol has distinct rival owners")
    assert not forbidden.exists() and not list(work.glob(".weaver-cue.*"))
print("Scoped staged mixed selectors preserve stock owner-qualified catalog, visibility, and selector warnings.")
PY
