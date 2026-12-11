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
import subprocess
from tempfile import TemporaryDirectory

module = Path.cwd()
lock = runpy.run_path(str(module / "locked-stock-graph.py"))
stock = lock["executable"](os.environ.get("WEAVER", "weaver"))
cue = lock["executable"](os.environ.get("CUE", "cue"))
assert lock["file_sha"](stock) == lock["STOCK"]
assert lock["file_sha"](cue) == "b1e73b13d87ed1812de7626108324600f478b9b862bc926f9a360ffd01d19297"
fixture = lock["SOURCE"] / "registry-test-v2-dep"
consumer, provider = fixture / "group_import_registry/registry", fixture / "published"
for directory, file, digest in (
    (consumer, "manifest.yaml", "da66915246dda9f576ef485e420a537daa5bdda99cdc1bbbb1c3be0afd5e0af8"),
    (consumer, "registry.yaml", "203535fdd3cf78fcd110bfb5e4edff10c114348aa3f10cceff8d78742728671b"),
    (provider, "manifest.yaml", "01b8406d5b47440bb26cc346e7e13e7951fbab7a1df5cedaad3386f5020e40fc"),
    (provider, "resolved.yaml", "3867a9ee25bd864f3d2846ea2536af5ec48d8a829d88ceb0c8cf071bef78ed4f"),
):
    assert lock["file_sha"](directory / file) == digest

contracts = [module / f"{file}.cue" for file in (
    "registry", "staged-dependency-graph", "staged-dependency-payload", "staged-public-group-offer",
)]
env = {**lock["ENV"], "CUE_REGISTRY": "none", "GOMEMLIMIT": "400MiB", "GOMAXPROCS": "2"}
decode = lambda p: lock["decode"](cue, p)
root, definition = [decode(consumer / f"{kind}.yaml") for kind in ("manifest", "registry")]
provider_manifest, provider_wire = [decode(provider / f"{kind}.yaml") for kind in ("manifest", "resolved")]
owner, root_url = provider_manifest["schema_url"], root["schema_url"]


def read_package(directory):
    return {k: decode(directory / f"{k}.yaml") for k in ("manifest", "resolved")}


def write_package(directory, package):
    directory.mkdir()
    for key, doc in package.items():
        (directory / f"{key}.yaml").write_text(json.dumps(doc))


def run(args, cwd, failure=None):
    result = subprocess.run(args, cwd=cwd, env=env, capture_output=True, timeout=15)
    if failure:
        assert result.returncode == 1 and not result.stdout and failure.encode() in result.stderr, result
        return None
    assert result.returncode == 0, result.stderr.decode()
    return result.stdout


def write_stage(path, fields):
    path.write_text("package registry\n" + "".join(f"{k}: {json.dumps(v)}\n" for k, v in fields.items()))


with TemporaryDirectory(prefix="weaver-group-package-") as temp:
    work = Path(temp)
    config = work / "weaver.toml"
    config.touch()

    def stock_package(source, target, cfg=config):
        run([stock, "--quiet", "--config", cfg, "registry", "package", "--v2", "--skip-policies",
             "--resolved-registry-uri", "resolved.yaml", "-r", source, "-o", target],
            lock["SOURCE"].parent)
        return read_package(target)

    def export_seed(wire):
        inputs = {
            "stagedGroupRootAuthority": root,
            "stagedGroupImportDefinition": definition,
            "stagedDependencyGraphInput": {
                "root_schema_url": root_url,
                "direct": [dep["schema_url"] for dep in root["dependencies"]],
                "packages": {owner: {
                    "manifest": {"schema_url": owner, "dependencies": [
                        dep["schema_url"] for dep in provider_manifest.get("dependencies", [])
                    ]},
                    "wire": {"schema_url": wire["schema_url"], "dependencies": wire.get("dependencies", [])},
                }},
            },
            "stagedDependencyWire": {owner: wire},
        }
        staged = work / "staged.cue"
        write_stage(staged, inputs)
        return json.loads(run([cue, "export", *contracts, staged, "-e", "stagedPublicGroupSeed"], work))

    def native_package(seed, failure=None):
        verified = work / "verified.cue"
        write_stage(verified, {
            "publication": seed["publication"],
            "_verifiedStagedPublicGroupImports": [seed["verified"]],
        })
        result = run([cue, "export", module / "registry.cue", module / "package.cue", verified,
                      "-e", "publicationArtifacts"], work, failure)
        return json.loads(result) if result is not None else None

    child = work / "child"
    write_package(child, {
        "manifest": {"file_format": "definition_manifest/2.0",
                     "schema_url": "https://example.test/group-readback/1.0.0",
                     "dependencies": [{"schema_url": root_url}]},
        "model": definition,
    })

    for direction in ("authored", "reversed"):
        wire, upstream, source = copy.deepcopy(provider_wire), provider, consumer
        if direction == "reversed":
            wire["registry"]["attribute_groups"][0]["attributes"].reverse()
            upstream, source = work / "reversed-provider", work / "reversed-root"
            write_package(upstream, {"manifest": provider_manifest, "resolved": wire})
            variant = copy.deepcopy(root)
            variant["dependencies"][0]["registry_path"] = str(upstream)
            write_package(source, {"manifest": variant, "model": definition})

        stock_out, native_out = work / f"stock-{direction}", work / f"native-{direction}"
        expected = stock_package(source, stock_out)
        seed = export_seed(wire)
        expect_order = ["server.address", "server.port"]
        if direction == "reversed":
            expect_order.reverse()
        assert seed["verified"]["payload"]["binding_order"] == expect_order
        native = native_package(seed)
        assert native == expected, (native, expected)
        assert native["resolved"]["registry"]["attributes"] == []
        group, = native["resolved"]["registry"]["attribute_groups"]
        assert native["resolved"]["dependencies"][group["provenance"]["source"]] == owner
        write_package(native_out, native)

        if direction == "authored" and (candidate := os.environ.get("WEAVER_CLI")):
            # Standalone executable CUE is not the host evidence route. Even
            # an otherwise valid pure proof may not opt that path in.
            denied = work / "standalone-proof-refusal"
            verified = work / "verified.cue"
            run([candidate, "--quiet", "--config", config, "registry", "package", "--v2", "--skip-policies",
                 "--cue-file", verified, "--resolved-registry-uri", "resolved.yaml", "-o", denied,
                 "--diagnostic-format", "json"], work, "_verifiedStagedPublicGroupImports")
            assert not denied.exists()

        readbacks = []
        for label, pkg in (("stock", stock_out), ("native", native_out)):
            overrides = work / f"{direction}-{label}.toml"
            overrides.write_text("[resolve.schema_url_overrides]\n" + "".join(
                f"{json.dumps(url)}={json.dumps(str(path))}\n"
                for url, path in ((root_url, pkg), (owner, upstream))
            ))
            readbacks.append(stock_package(child, work / f"child-{direction}-{label}", overrides))
        assert readbacks[0] == readbacks[1]
        downstream = readbacks[1]["resolved"]
        assert downstream["registry"]["attributes"] == []
        read_group, = downstream["registry"]["attribute_groups"]
        members = [downstream["attribute_catalog"][use["base"]] for use in read_group["attributes"]]
        assert [member["key"] for member in members] == expect_order
        assert downstream["dependencies"][read_group["provenance"]["source"]] == owner
        assert all(downstream["dependencies"][member["provenance"]["source"]] == owner for member in members)

    # Authored CUE may constrain canonical fields as well as registry
    # declarations. Neither lane authorizes replacing a witnessed group.
    seed = export_seed(provider_wire)
    verified = work / "public-group-boundary.cue"
    payload = seed["verified"]["payload"]

    def refuse_model(fields, reason):
        write_stage(verified, {"publication": seed["publication"], **fields})
        for expression in ("resolvedRegistry", "publicationArtifacts",
                           "resolvedRegistry.imported_public_attribute_groups",
                           "publicationArtifacts.resolved.registry.attribute_groups"):
            run([cue, "export", module / "registry.cue", module / "package.cue", verified,
                 "-e", expression], work, reason)

    # An unrelated, ordinary attribute dependency supplies the exact same
    # URL. It never establishes a public-group import proof.
    local = {"type": "string", "brief": "A local attribute.", "stability": "stable"}
    refuse_model({
        "registry": {"attribute_dependency": owner, "attributes": {"lab.local": local}},
        "dependencyInputs": {"attributeProvider": {"schema_url": owner, "attributes": {"lab.provider": local}}},
        "resolvedRegistry": {"imported_public_attribute_groups": {"server.common": payload}},
    }, "require a verified staged proof")
    for constraints, reason in (
        ({"lab.unwitnessed": {**payload, "id": "lab.unwitnessed"}}, "field not allowed"),
        ({"server.common": {"note": "Not part of the staged group."}}, "differ from the sealed staged proof"),
    ):
        refuse_model({
            "_verifiedStagedPublicGroupImports": [seed["verified"]],
            "resolvedRegistry": {"imported_public_attribute_groups": constraints},
        }, reason)
    excluded = copy.deepcopy(seed["verified"])
    excluded["payload"]["annotations"] = {"dependency_resolution": {"exclude": True}}
    refuse_model({"_verifiedStagedPublicGroupImports": [excluded]}, "cannot publish an excluded import")

    # A supplied malformed typed seed is an error, not an omitted import.
    seed["verified"]["payload"]["binding_order"] = ["server.address", "not.a.member"]
    native_package(seed, "order does not match its exact bound members")

peak = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss
assert peak < 1024 * 1024, f"child peak RSS was {peak} KiB"
print(f"Staged public group: locked stock package, both member orders, downstream readback and fail-closed seed ({peak} KiB peak).")
PY
