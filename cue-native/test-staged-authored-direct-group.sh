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
    "registry", "import-v2", "staged-dependency-graph", "staged-dependency-payload",
    "staged-public-group-offer", "staged-authored-direct-group", "verify-dependencies", "staged-public-group-host",
)]
env = {**lock["ENV"], "CUE": str(cue), "CUE_REGISTRY": "none", "GOMEMLIMIT": "400MiB", "GOMAXPROCS": "2"}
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

    def admission(authored, source, providers, failure=None):
        paths = []

        def artifact(label, doc):
            raw, decoded = work / f"{label}.yaml", work / f"{label}.cue"
            raw.write_text(json.dumps(doc))
            run([cue, "import", "-f", "-p", "registry", "--list", "-l", f"_{label}:",
                 "yaml:", raw, "-o", decoded], work)
            paths.append(decoded)

        artifact("stagedSelectorsManifest", authored)
        artifact("stagedSelectorsDefinition", source)
        provider_rows = []
        for position, (manifest, wire) in enumerate(providers):
            artifact(f"manifest{position}", manifest)
            artifact(f"wire{position}", wire)
            provider_rows.append(f"{{manifest: _manifest{position}, wire: _wire{position}}}")
        inventory = work / "inventory.cue"
        inventory.write_text("package registry\n_cliProviders: [" + ",".join(provider_rows) + "]\n")
        output = run([cue, "export", *contracts, *paths, inventory,
                      "-e", "stagedAuthoredDirectGroupSeed"], work, failure)
        return json.loads(output) if output is not None else None

    def native_package(seed, target, failure=None):
        verified = work / "verified.cue"
        write_stage(verified, {
            "publication": seed["publication"],
            "source": seed["local_source"],
            "_verifiedStagedPublicGroupImports": [seed["verified"]],
        })
        result = run([module / "package.sh", target, module / "import-v2.cue", verified], work, failure)
        return read_package(target) if result is not None else None

    def stock_variant(label, authored):
        source = work / label
        variant = copy.deepcopy(root)
        variant["dependencies"][0]["registry_path"] = str(provider)
        write_package(source, {"manifest": variant, "model": authored})
        return stock_package(source, work / f"stock-{label}")

    def decoded_bindings(package):
        # On the same-name shadow control stock may assign different
        # physical row numbers. Compare whole decoded, dereferenced facts.
        wire = package["resolved"]
        catalog = wire["attribute_catalog"]
        wire["attribute_catalog"] = sorted(catalog, key=lambda row: json.dumps(row, sort_keys=True))
        registry = wire["registry"]
        registry["attributes"] = [catalog[i] for i in registry["attributes"]]
        for group in registry["attribute_groups"]:
            for use in group["attributes"]:
                use["definition"] = catalog[use.pop("base")]
        return package

    peers = [(provider_manifest, provider_wire)]
    pinned = stock_package(consumer, work / "stock-intact")
    seed = admission(root, definition, peers)
    intact = native_package(seed, work / "native-intact")
    assert intact == pinned
    assert intact["resolved"]["registry"]["attributes"] == []

    # The same native semantic seed is a valid proof in the pure
    # experiment, but is never an admission token for ordinary CUE.
    standalone = work / "standalone-group.cue"
    write_stage(standalone, {
        "publication": seed["publication"],
        "_verifiedStagedPublicGroupImports": [seed["verified"]],
    })
    fuse = work / "unavailable_group_proof.cue"
    write_stage(fuse, {"_verifiedStagedPublicGroupImports": []})
    run([cue, "export", module / "registry.cue", module / "package.cue", standalone, fuse,
         "-e", "publicationArtifacts"], work, "_verifiedStagedPublicGroupImports")

    local = {"key": "server.port", "type": "string", "brief": "A locally defined port.",
             "stability": "stable", "examples": ["local"]}
    shadow = {**definition, "attributes": [local]}
    shadow_stock = stock_variant("shadow", shadow)
    shadow_seed = admission(root, shadow, peers)
    assert shadow_seed["local_source"]["attributes"] == [local]
    shadow_native = native_package(shadow_seed, work / "native-shadow")
    assert decoded_bindings(shadow_native) == decoded_bindings(shadow_stock)
    catalog, = shadow_native["resolved"]["registry"]["attributes"]
    group, = shadow_native["resolved"]["registry"]["attribute_groups"]
    foreign = next(use["definition"] for use in group["attributes"] if use["definition"]["key"] == local["key"])
    assert catalog["type"] == "string" and "provenance" not in catalog
    assert foreign["type"] == "int"
    assert shadow_native["resolved"]["dependencies"][foreign["provenance"]["source"]] == owner

    failed = work / "must-not-exist"
    forged = {**definition, "attributes": [{**local, "provenance": {"source": owner}}]}
    assert admission(root, forged, peers, "field not allowed") is None
    patterned = {**definition, "imports": {"attribute_groups": ["server.*"]}}
    assert admission(root, patterned, peers, "out of bound") is None
    unpinned = copy.deepcopy(root)
    unpinned["dependencies"][0]["schema_url"] = "https://example.test/unwitnessed/1.0.0"
    assert admission(unpinned, definition, peers, "unwitnessed/1.0.0") is None
    assert admission(root, definition, [*peers, *peers], "duplicate exact manifest owner") is None
    wrong_wire = {**provider_wire, "schema_url": "https://example.test/false-owner/1.0.0"}
    assert admission(root, definition, [(provider_manifest, wrong_wire)], "owner does not match") is None

    rival_url = "https://example.test/rival/1.0.0"
    ambiguous = copy.deepcopy(root)
    ambiguous["dependencies"].append({"schema_url": rival_url})
    rivals = [*peers, ({**provider_manifest, "schema_url": rival_url}, {**provider_wire, "schema_url": rival_url})]
    assert admission(ambiguous, definition, rivals, "one eligible exact direct offer") is None

    relay_wire = copy.deepcopy(provider_wire)
    relay_wire["schema_url"] = rival_url
    relay_wire["dependencies"] = [owner]
    relay_wire["registry"]["attribute_groups"] = []
    relay_manifest = {**provider_manifest, "schema_url": rival_url, "dependencies": [{"schema_url": owner}]}
    assert admission(ambiguous, definition, [*peers, (relay_manifest, relay_wire)],
                     "require closed direct published artifacts") is None

    collision = {**definition, "attribute_groups": [
        {"id": "server.common", "visibility": "public", "brief": "Collision.", "stability": "stable"}
    ]}
    collision_seed = admission(root, collision, peers)
    assert native_package(collision_seed, failed, "collides with a local declaration") is None
    assert not failed.exists()
    before = [(f.name, f.read_bytes(), f.stat().st_ino) for f in (work / "native-intact").iterdir()]
    assert native_package(seed, work / "native-intact", "Output already exists") is None
    assert before == [(f.name, f.read_bytes(), f.stat().st_ino) for f in (work / "native-intact").iterdir()]

    # The same pure contract is verified even without a compiled candidate.
    # When supplied by the release gate, compare the actual existing CLI
    # route and assert the policy and lexical parser refuse before writing.
    if candidate := os.getenv("WEAVER_CLI"):
        cli = lock["executable"](candidate)
        cli_provider = work / "cli-provider"
        write_package(cli_provider, {"manifest": provider_manifest, "resolved": provider_wire})
        request = work / "cli-request.json"
        (work / "cli-manifest.yaml").write_text(json.dumps(root))
        source_file = work / "cli-model.yaml"
        source_file.write_text(json.dumps(definition))
        request.write_text(json.dumps({
            "root_manifest": "cli-manifest.yaml", "root_definition": "cli-model.yaml",
            "providers": [{"manifest": "cli-provider/manifest.yaml", "wire": "cli-provider/resolved.yaml"}],
        }))

        def cli_publish(label, arguments, expected=None, error=None, normalize=False, occupied=False):
            target = work / f"cli-{label}"
            if occupied:
                target.mkdir()
                sentinel = target / "sentinel"
                sentinel.write_bytes(b"leave the existing output alone")
                fingerprint = (sentinel.stat().st_ino, sentinel.read_bytes())
            invocation = [cli, "--quiet", "--config", config, "registry", "package", "--v2",
                          "--staged-base-selectors-request", request, "--resolved-registry-uri", "resolved.yaml",
                          "-o", target, *arguments]
            result = subprocess.run(invocation, cwd=work, env=env, capture_output=True, timeout=25)
            if error:
                assert result.returncode != 0 and not result.stdout, result
                assert error.encode() in result.stderr, result
                if occupied:
                    assert list(target.iterdir()) == [sentinel]
                    assert (sentinel.stat().st_ino, sentinel.read_bytes()) == fingerprint
                else:
                    assert not target.exists(), result
            else:
                assert result.returncode == 0, result
                actual = read_package(target)
                assert (decoded_bindings(actual) if normalize else actual) == expected

        untouched = work / "cli-standalone-must-not-exist"
        refused = subprocess.run(
            [cli, "--quiet", "--config", config, "registry", "package", "--v2", "--skip-policies",
             "--cue-file", standalone, "--resolved-registry-uri", "resolved.yaml", "-o", untouched],
            cwd=work, env=env, capture_output=True, timeout=25)
        assert refused.returncode != 0 and not refused.stdout and not untouched.exists(), refused
        assert b"_verifiedStagedPublicGroupImports" in refused.stderr, refused
        cli_publish("intact", ["--skip-policies"], expected=pinned)
        source_file.write_text(json.dumps(shadow))
        cli_publish("shadow", ["--skip-policies"], expected=shadow_stock, normalize=True)
        source_file.write_text(json.dumps(definition))
        cli_publish("occupied", ["--skip-policies"], error="Failed to write output file", occupied=True)
        cli_publish("implicit-policy", [], error="requires --skip-policies")
        policy_file = work / "policy.cue"
        policy_file.write_text("package registry\npackagePolicy: {}\n")
        cli_publish("standalone-policy", ["--cue-policy-file", policy_file], error="policy")
        source_file.write_text(json.dumps({**definition, "imports": {
            "attribute_groups": ["server.common"], "metrics": ["server.request.duration"],
        }}))
        cli_publish("mixed-kinds", ["--skip-policies"], error="field not allowed")
        source_file.write_text(json.dumps({**definition, "imports": {"attribute_groups": None}}))
        cli_publish("null-group-selector", ["--skip-policies"], error="null")
        source_file.write_bytes((consumer / "registry.yaml").read_bytes() +
                                b"\nimports: {attribute_groups: [server.common]}\n")
        cli_publish("duplicate-yaml-key", ["--skip-policies"], error="duplicate")
        source_file.write_text(json.dumps(definition))
        provider_file = cli_provider / "resolved.yaml"
        provider_file.write_text(json.dumps(wrong_wire))
        cli_publish("wrong-wire-owner", ["--skip-policies"], error="owner does not match")
        provider_file.write_text(json.dumps(provider_wire))
        other = work / "cli-rival"
        write_package(other, {
            "manifest": {**provider_manifest, "schema_url": rival_url},
            "resolved": {**provider_wire, "schema_url": rival_url},
        })
        (work / "cli-manifest.yaml").write_text(json.dumps(ambiguous))
        staged_request = json.loads(request.read_bytes())
        staged_request["providers"].append({"manifest": "cli-rival/manifest.yaml", "wire": "cli-rival/resolved.yaml"})
        request.write_text(json.dumps(staged_request))
        cli_publish("ambiguous-owner", ["--skip-policies"], error="exact direct offer")
        print("Built staged public group CLI matched stock with owner-qualified local shadow; refusals preserved output.")

peak = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss
assert peak < 1024*1024
print(f"Direct authored public group: exact stock artifacts, local shadow, atomic refusal ({peak} KiB peak).")
PY
