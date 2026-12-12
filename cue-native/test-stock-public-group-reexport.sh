#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")"
exec python3 - <<'PY'
import copy
import json
import os
from pathlib import Path
import resource
import runpy
import shutil
import subprocess
from tempfile import TemporaryDirectory

module = Path.cwd()
lock = runpy.run_path(str(module / "locked-stock-graph.py"))
stock = lock["executable"](os.environ.get("WEAVER", "weaver"))
cue = lock["executable"](os.environ.get("CUE", "cue"))
assert lock["file_sha"](stock) == lock["STOCK"]
assert lock["file_sha"](cue) == "b1e73b13d87ed1812de7626108324600f478b9b862bc926f9a360ffd01d19297"
fixture = lock["SOURCE"] / "registry-test-v2-dep"
leaf, middle, silent = [fixture / p for p in (
    "published", "group_import_registry/registry", "consumer_registry/registry",
)]
for directory, file, digest in (
    (leaf, "manifest.yaml", "01b8406d5b47440bb26cc346e7e13e7951fbab7a1df5cedaad3386f5020e40fc"),
    (leaf, "resolved.yaml", "3867a9ee25bd864f3d2846ea2536af5ec48d8a829d88ceb0c8cf071bef78ed4f"),
    (middle, "manifest.yaml", "da66915246dda9f576ef485e420a537daa5bdda99cdc1bbbb1c3be0afd5e0af8"),
    (middle, "registry.yaml", "203535fdd3cf78fcd110bfb5e4edff10c114348aa3f10cceff8d78742728671b"),
    (silent, "manifest.yaml", "55d3a8fd4521b1dd13f0abcb731c9e121e7e75d8370bb1bc9553e48488951fa6"),
    (silent, "registry.yaml", "e01956fd64523366578ff1013a339dbf4ce8687d1462d5fd42e543bc03d1d417"),
):
    assert lock["file_sha"](directory / file) == digest

env = {**lock["ENV"], "CUE_REGISTRY": "none", "GOMEMLIMIT": "400MiB", "GOMAXPROCS": "2"}
decode = lambda p: lock["decode"](cue, p)
leaf_manifest, leaf_wire = [decode(leaf / f"{part}.yaml") for part in ("manifest", "resolved")]
leaf_url = leaf_manifest["schema_url"]
top_url = "https://example.test/authored-group-reexport/1.0.0"
key = "server.common"


def pick(wire):
    group, = [row for row in wire["registry"]["attribute_groups"] if row["id"] == key]
    closure = wire.get("dependencies", [])

    def owner(row):
        return closure[row["provenance"]["source"]] if "provenance" in row else wire["schema_url"]

    return {
        "owner": owner(group),
        "header": {k: v for k, v in group.items() if k not in {"attributes", "provenance"}},
        "members": [
            {"owner": owner(wire["attribute_catalog"][ref["base"]]),
             "requirement_level": ref["requirement_level"],
             "attribute": {k: v for k, v in wire["attribute_catalog"][ref["base"]].items() if k != "provenance"}}
            for ref in group["attributes"]
        ],
    }


def yaml_pair(directory, manifest, wire):
    directory.mkdir()
    (directory / "manifest.yaml").write_text(json.dumps(manifest))
    (directory / "resolved.yaml").write_text(json.dumps(wire))
    return directory


with TemporaryDirectory(prefix="weaver-authored-group-reexport-stock-") as tmp:
    work = Path(tmp)
    config = work / "weaver.toml"
    config.touch()

    def package(source, output, cfg=config):
        command = [stock, "--quiet", "--config", cfg, "registry", "package", "--v2", "--skip-policies",
                   "--diagnostic-format", "json", "--resolved-registry-uri", "resolved.yaml", "-r", source, "-o", output]
        got = subprocess.run(command, cwd=lock["SOURCE"].parent, env=env, capture_output=True, timeout=10)
        assert got.returncode == 0 and not got.stdout, got
        return (decode(output / "manifest.yaml"), decode(output / "resolved.yaml"),
                json.loads(got.stderr or "[]"))

    def top(label, via, pair, added=()):
        source = work / f"source-{label}"
        source.mkdir()
        (source / "manifest.yaml").write_text(json.dumps({
            "file_format": "definition_manifest/2.0", "schema_url": top_url,
            "dependencies": [{"schema_url": via}, *({"schema_url": url} for url in added)],
        }))
        # Only the root manifest/wiring is derived. The authored group
        # selector is the exact intact upstream fixture bytes.
        (source / "model.yaml").write_bytes((middle / "registry.yaml").read_bytes())
        cfg = work / f"{label}.toml"
        cfg.write_text("[resolve.schema_url_overrides]\n" + "".join(
            f"{json.dumps(url)}={json.dumps(str(path))}\n" for url, path in {via: pair, leaf_url: leaf}.items()
        ))
        return package(source, work / f"package-{label}", cfg)

    mid_pair, silent_pair = work / "middle-pair", work / "silent-pair"
    mid_manifest, mid_wire, _ = package(middle, mid_pair)
    silent_manifest, silent_wire, _ = package(silent, silent_pair)
    mid_url, silent_url = mid_manifest["schema_url"], silent_manifest["schema_url"]
    assert [dep["schema_url"] for dep in mid_manifest["dependencies"]] == [leaf_url]
    assert [dep["schema_url"] for dep in silent_manifest["dependencies"]] == [leaf_url]
    assert mid_wire["dependencies"] == silent_wire["dependencies"] == [leaf_url]
    assert mid_wire["registry"]["attributes"] == []
    assert silent_wire["registry"]["attribute_groups"] == []

    manifest, wire, diag = top("authored", mid_url, mid_pair)
    expected = pick(leaf_wire)
    assert not any("UnmatchedImport" in row["error"] for row in diag)
    assert manifest["dependencies"] == [{"schema_url": mid_url}]
    assert wire["dependencies"] == sorted([mid_url, leaf_url])
    assert wire["registry"]["attributes"] == []
    assert pick(wire) == pick(mid_wire) == expected
    assert expected["owner"] == leaf_url
    assert [row["attribute"]["key"] for row in expected["members"]] == ["server.address", "server.port"]
    assert [row["requirement_level"] for row in expected["members"]] == ["required", "recommended"]
    assert all(row["owner"] == leaf_url for row in expected["members"])

    _, invisible, diag = top("silent", silent_url, silent_pair)
    assert invisible["dependencies"] == sorted([silent_url, leaf_url])
    assert invisible["registry"]["attribute_groups"] == []
    warnings = [row["error"]["UnmatchedImport"] for row in diag if "UnmatchedImport" in row["error"]]
    assert warnings == [{"pattern": key, "signal": "attribute_groups"}], diag

    def checked_graph(mid_manifest, mid_wire, raw_root, *, refusal=False):
        root = decode(raw_root)
        pairs = ((leaf_manifest, leaf_wire), (mid_manifest, mid_wire))
        normalized = {
            "root_schema_url": root["schema_url"],
            "direct": [dep["schema_url"] for dep in root["dependencies"]],
            "packages": {manifest["schema_url"]: {
                "manifest": {"schema_url": manifest["schema_url"], "dependencies": [
                    dep["schema_url"] for dep in manifest.get("dependencies", [])
                ]},
                "wire": {"schema_url": wire["schema_url"], "dependencies": wire.get("dependencies", [])},
            } for manifest, wire in pairs},
        }
        facts = work / "graph-facts.cue"
        facts.write_text("package registry\nstagedDependencyGraphInput: " + json.dumps(normalized) + "\n")
        base = [cue, "export", module / "registry.cue", module / "staged-dependency-graph.cue"]
        result = subprocess.run([*base, facts, "-e", "stagedDependencyGraph"],
                                cwd=work, env=env, capture_output=True, timeout=10)
        if refusal:
            assert result.returncode == 1 and not result.stdout, result
            assert b"staged wire closure differs from witnessed selection" in result.stderr, result
            return
        assert result.returncode == 0, result
        return json.loads(result.stdout), normalized, pairs, root

    graph, input_graph, pairs, authored_root = checked_graph(
        mid_manifest, mid_wire, work / "source-authored/manifest.yaml")
    assert graph["observed"] == {top_url: [mid_url], mid_url: [leaf_url], leaf_url: []}
    assert graph["closure"] == sorted([mid_url, leaf_url])
    silent_graph, silent_input, silent_artifacts, silent_root = checked_graph(
        silent_manifest, silent_wire, work / "source-silent/manifest.yaml")
    assert silent_graph["observed"][silent_url] == [leaf_url]

    def witness(root, graph_input, physical_pairs, refusal=None):
        # Intake preserves pair identity independently of input order.
        # The canonical normalized maps are keyed by exact Manifest URLs.
        ordered = [m["schema_url"] for m, _ in physical_pairs]
        normalized = {**graph_input, "packages": {url: graph_input["packages"][url] for url in ordered}}
        facts = work / "reexport-facts.cue"
        facts.write_text("package registry\n" + "".join(f"{k}: {json.dumps(v)}\n" for k, v in {
            "stagedDependencyGraphInput": normalized,
            "stagedDependencyWire": {m["schema_url"]: w for m, w in physical_pairs},
            "stagedGroupRootAuthority": root,
            "stagedGroupImportDefinition": decode(middle / "registry.yaml"),
        }.items()))
        result = subprocess.run(
            [cue, "export", module / "registry.cue", module / "staged-dependency-graph.cue",
             module / "staged-dependency-payload.cue", module / "staged-public-group-offer.cue",
             module / "staged-public-group-reexport.cue", facts, "-e", "stagedPublicGroupReexportProof"],
            cwd=work, env=env, capture_output=True, timeout=10)
        if refusal is not None:
            assert result.returncode == 1 and not result.stdout and refusal.encode() in result.stderr, result
            return
        assert result.returncode == 0, result
        return json.loads(result.stdout)

    imported = witness(authored_root, input_graph, pairs)
    assert imported == witness(authored_root, input_graph, tuple(reversed(pairs)))
    key_name = {"kind": "attribute_group", "namespace": "base", "id": key}
    assert imported["binding"] == {
        "symbol": key_name, "encounters": [{"via": mid_url, "original_owner": leaf_url}],
        "selected_owner": leaf_url,
    }
    # Stock is the physical package/readback oracle, not an input to
    # native proof selection. Compare the entire normalized group.
    stock_readback = pick(wire)
    assert imported["snapshot"] == {
        "symbol": key_name, "defining_owner": stock_readback["owner"],
        "header": stock_readback["header"],
        "binding_order": [entry["attribute"]["key"] for entry in stock_readback["members"]],
        "members": [
            {"key": entry["attribute"]["key"], "payload": {
                **{field: datum for field, datum in entry["attribute"].items() if field != "key"},
                "provenance": {"source": entry["owner"]},
                "requirement_level": entry["requirement_level"],
            }} for entry in stock_readback["members"]
        ],
    }
    witness(silent_root, silent_input, silent_artifacts, "one eligible exact re-export offer")

    changed_order = copy.deepcopy(mid_wire)
    changed_order["registry"]["attribute_groups"][0]["attributes"].reverse()
    witness(authored_root, input_graph, (pairs[0], (mid_manifest, changed_order)),
            "payload or member order differs from exact origin")
    changed_provenance = copy.deepcopy(mid_wire)
    use = changed_provenance["registry"]["attribute_groups"][0]["attributes"][0]
    changed_provenance["attribute_catalog"][use["base"]]["provenance"] = {"source": 1}
    witness(authored_root, input_graph, (pairs[0], (mid_manifest, changed_provenance)), "member provenance does not name its exact origin")
    missing_provenance = copy.deepcopy(mid_wire)
    del missing_provenance["attribute_catalog"][use["base"]]["provenance"]
    witness(authored_root, input_graph, (pairs[0], (mid_manifest, missing_provenance)), "member requires explicit wire provenance")

    # The existing direct host semantics must NOT become a relay lane.
    # Exercise just its exact pure CUE admission, no compiled candidate.
    direct = work / "direct-boundary.cue"
    direct.write_text("package registry\n" + "".join(f"{key}: {json.dumps(value)}\n"
        for key, value in {
            "stagedDependencyGraphInput": input_graph,
            "stagedDependencyWire": {manifest["schema_url"]: wire for manifest, wire in pairs},
            "stagedGroupRootAuthority": authored_root,
            "stagedGroupImportDefinition": decode(work / "source-authored/model.yaml"),
        }.items()))
    result = subprocess.run(
        [cue, "export", module / "registry.cue", module / "staged-dependency-graph.cue",
         module / "staged-dependency-payload.cue", module / "staged-public-group-offer.cue",
         direct, "-e", "stagedPublicGroupProof"], cwd=work, env=env, capture_output=True, timeout=10)
    assert result.returncode == 1 and not result.stdout, result
    assert b"closed provider headers" in result.stderr, result

    def host_admit(root, physical_pairs, failure=None):
        intake = work / "private-host-input.cue"
        intake.write_text("package registry\n" + "".join(f"{k}: {json.dumps(v)}\n" for k, v in {
            "_stagedSelectorsManifest": [root],
            "_stagedSelectorsDefinition": [decode(middle / "registry.yaml")],
            "_cliProviders": [{"manifest": [m], "wire": [w]} for m, w in physical_pairs],
        }.items()))
        result = subprocess.run(
            [cue, "export", *(module / name for name in [
                "registry.cue", "staged-dependency-graph.cue", "staged-dependency-payload.cue",
                "verify-dependencies.cue", "import-v2.cue", "staged-public-group-offer.cue",
                "staged-public-group-reexport.cue", "staged-authored-direct-group.cue",
                "staged-public-group-reexport-host.cue",
            ]), intake, "-e", "stagedAuthoredReexportGroupSeed"],
            cwd=work, env=env, capture_output=True, timeout=10)
        if failure:
            assert result.returncode and not result.stdout and failure.encode() in result.stderr, result
            return
        assert result.returncode == 0, result
        return json.loads(result.stdout)

    seed = host_admit(authored_root, pairs)
    assert seed == host_admit(authored_root, tuple(reversed(pairs)))
    assert seed["verified"]["admission"] == "exact_carrier"
    assert seed["verified"]["binding"] == imported["binding"]
    host_admit(silent_root, silent_artifacts, "one eligible exact re-export offer")
    host_admit(authored_root, (pairs[0], (mid_manifest, changed_order)), "payload or member order differs")
    fake_root = {**authored_root, "dependencies": [{"schema_url": leaf_url}]}
    host_admit(fake_root, pairs, "staged")
    host_admit(authored_root, (pairs[0], pairs[0]), "duplicate exact manifest owner")
    host_admit(authored_root, ((mid_manifest, leaf_wire), (leaf_manifest, mid_wire)), "staged package owner does not match manifest and wire")
    direct_manifest, direct_wire, _ = top("direct", leaf_url, leaf)
    assert pick(direct_wire) == expected
    assert direct_manifest["dependencies"] == [{"schema_url": leaf_url}]
    assert direct_wire["dependencies"] == [leaf_url]
    verified = work / "private-host-seed.cue"
    verified.write_text("package registry\n_verifiedGroupSeed: " + json.dumps(seed) +
        "\npublication: _verifiedGroupSeed.publication\nsource: _verifiedGroupSeed.local_source\n"
        "_verifiedStagedPublicGroupImports: [_verifiedGroupSeed.verified]\n")
    out = work / "canonical-package"
    got = subprocess.run([module / "package.sh", out, module / "import-v2.cue", verified],
                         cwd=work, env=env, capture_output=True, timeout=10)
    assert got.returncode == 0 and not got.stdout, got
    assert (decode(out / "manifest.yaml"), decode(out / "resolved.yaml")) == (manifest, wire)
    fuse = work / "standalone-fuse.cue"
    fuse.write_text("package registry\n_verifiedStagedPublicGroupImports: []\n")
    got = subprocess.run(
        [cue, "export", module / "registry.cue", module / "import-v2.cue", module / "package.cue",
         verified, fuse, "-e", "publicationArtifacts"],
        cwd=work, env=env, capture_output=True, timeout=10)
    assert got.returncode != 0 and not got.stdout, got

    opaque = copy.deepcopy(mid_manifest)
    del opaque["dependencies"]
    opaque_pair = yaml_pair(work / "opaque-pair", opaque, mid_wire)
    _, opaque_wire, _ = top("opaque-history", mid_url, opaque_pair)
    # Stock's published-reader compatibility may accept opaque history;
    # this is NOT a verified authored edge and the strict draft must hold.
    assert pick(opaque_wire) == expected
    checked_graph(opaque, mid_wire, work / "source-opaque-history/manifest.yaml", refusal=True)
    host_admit(authored_root, (pairs[0], (opaque, mid_wire)), "staged wire closure differs from witnessed selection")
    opaque_input = copy.deepcopy(input_graph)
    opaque_input["packages"][mid_url]["manifest"]["dependencies"] = []
    witness(authored_root, opaque_input, (pairs[0], (opaque, mid_wire)),
            "staged wire closure differs from witnessed selection")

    if candidate_path := os.environ.get("WEAVER_REEXPORT_CLI"):
        cli = lock["executable"](candidate_path)
        assert lock["file_sha"](cli) != lock["STOCK"]
        local_leaf = work / "leaf-pair"
        shutil.copytree(leaf, local_leaf)
        request_path = work / "request.json"

        def publish(root, definition, artifacts, dest, *, option="--staged-group-reexport-request",
                    policy=True, extra=(), cfg=config):
            request_path.write_text(json.dumps({
                "root_manifest": str(root.relative_to(work)),
                "root_definition": str(definition.relative_to(work)),
                "providers": [{part: str((path / (file + ".yaml")).relative_to(work))
                               for part, file in (("manifest", "manifest"), ("wire", "resolved"))}
                              for path in artifacts],
            }))
            return subprocess.run([cli, "--quiet", "--config", cfg, "registry", "package", "--v2",
                "--diagnostic-format", "json", "--resolved-registry-uri", "resolved.yaml",
                "-o", dest, option, request_path, *(("--skip-policies",) if policy else ()), *extra],
                cwd=work, env=env, capture_output=True, timeout=30)

        root = work / "source-authored/manifest.yaml"
        definition = work / "source-authored/model.yaml"
        exact = (local_leaf, mid_pair)
        for ordinal, order in enumerate((exact, tuple(reversed(exact)))):
            output = work / f"compiled-reexport-{ordinal}"
            result = publish(root, definition, order, output)
            assert result.returncode == 0 and not result.stdout, result
            assert (decode(output / "manifest.yaml"), decode(output / "resolved.yaml")) == (manifest, wire)
        unknown = work / "unknown.yaml"
        raw = definition.read_bytes()
        assert raw.count(key.encode()) == 1, raw
        unknown.write_bytes(raw.replace(key.encode(), b"server.unknown"))
        root_direct = work / "direct-root.yaml"
        root_direct.write_text(json.dumps(fake_root))
        altered_pair = yaml_pair(work / "altered-pair", mid_manifest, changed_order)
        copied_leaf = work / "second-leaf"
        shutil.copytree(local_leaf, copied_leaf)
        swapped_leaf = yaml_pair(work / "swapped-leaf", leaf_manifest, mid_wire)
        swapped_carrier = yaml_pair(work / "swapped-carrier", mid_manifest, leaf_wire)
        direct_out = work / "compiled-direct"
        result = publish(root_direct, definition, (local_leaf,), direct_out,
                         option="--staged-base-selectors-request")
        assert result.returncode == 0 and not result.stdout, result
        assert (decode(direct_out / "manifest.yaml"), decode(direct_out / "resolved.yaml")) == (
            direct_manifest, direct_wire)
        caller_config = work / "caller.toml"
        caller_config.write_text("[resolve.schema_url_overrides]\n" +
                                 f"{json.dumps(mid_url)}={json.dumps(str(mid_pair))}\n")
        occupied_file = work / "occupied-file"
        occupied_file.write_bytes(b"do not overwrite\x00")
        occupied_inode = occupied_file.stat().st_ino
        result = publish(root, definition, exact, occupied_file)
        assert result.returncode != 0 and not result.stdout and b"occupied-file" in result.stderr, result
        assert occupied_file.stat().st_ino == occupied_inode and occupied_file.read_bytes() == b"do not overwrite\x00"
        occupied = work / "occupied"
        occupied.mkdir()
        marker = occupied / "unchanged.txt"
        marker.write_text("retain")
        inode = marker.stat().st_ino
        result = publish(root, definition, exact, occupied)
        assert result.returncode != 0 and not result.stdout and b"occupied" in result.stderr, result
        assert [p.name for p in occupied.iterdir()] == ["unchanged.txt"]
        assert marker.read_text() == "retain" and marker.stat().st_ino == inode
        controls = [
            (root, definition, (local_leaf, local_leaf), "repeated artifact path", {}),
            (root, definition, (local_leaf, copied_leaf), "duplicate exact manifest owner", {}),
            (root, definition, (swapped_leaf, swapped_carrier), "staged package owner does not match manifest and wire", {}),
            (root, definition, exact, "requires policy skipping", {"cfg": caller_config}),
            (work / "source-silent/manifest.yaml", definition, (local_leaf, silent_pair),
                "one eligible exact re-export offer", {}),
            (root, definition, (local_leaf, opaque_pair),
                "staged wire closure differs from witnessed selection", {}),
            (root, definition, (local_leaf, altered_pair), "payload or member order differs", {}),
            (root, unknown, exact, "one eligible exact re-export offer", {}),
            (root_direct, definition, (local_leaf,), "exactly two artifact pairs", {}),
            (root_direct, definition, exact, "staged", {}),
            (root, definition, exact, "closed provider headers", {"option": "--staged-base-selectors-request"}),
            (root, definition, exact, "requires policy skipping", {"policy": False}),
        ]
        for number, (m, model, artifacts, reason, options) in enumerate(controls):
            absent = work / f"refusal-{number}"
            for output in (absent, occupied):
                result = publish(m, model, artifacts, output, **options)
                assert result.returncode != 0 and not result.stdout and reason.encode() in result.stderr, result
                assert not absent.exists()
                assert [p.name for p in occupied.iterdir()] == ["unchanged.txt"]
                assert marker.read_text() == "retain" and marker.stat().st_ino == inode
        generated_help = subprocess.run(
            [cli, "--quiet", "markdown-help"], cwd=work, env=env, capture_output=True, timeout=30)
        assert generated_help.returncode == 0, generated_help
        assert generated_help.stdout == (module.parent / "docs/usage.md").read_bytes(), (
            "Regenerate and review docs/usage.md using the rebuilt candidate's --quiet markdown-help"
        )
        print("Compiled explicit group re-export matches complete stock wire; closed routes never retry or write.")

    # The ignored Rust bridge test uses these actual stock artifacts,
    # not the CUE oracle's reconstructed input maps or verified seed.
    if destination := os.environ.get("WEAVER_REEXPORT_TEST_FIXTURE"):
        dest = Path(destination)
        dest.mkdir()
        for label, source in (("leaf", leaf), ("carrier", mid_pair),
                              ("silent", silent_pair), ("expected", work / "package-authored")):
            (dest / label).mkdir()
            for file in ("manifest.yaml", "resolved.yaml"):
                shutil.copyfile(source / file, dest / label / file)
        for label in ("authored", "silent"):
            source = work / f"source-{label}"
            shutil.copyfile(source / "manifest.yaml", dest / f"root-{label}.yaml")
        shutil.copyfile(middle / "registry.yaml", dest / "model.yaml")

peak = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss
assert peak < 1024 * 1024
print(f"Pinned stock and typed group re-export, order/provenance, silent/opaque refusals and direct hold passed ({peak} KiB peak).")
PY
