#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
exec python3 - "${WEAVER_CLI:?provide candidate Weaver executable}" <<'PY'
import copy
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

candidate = Path(shutil.which(sys.argv[1]) or sys.argv[1]).resolve(strict=True)
oracle = Path("cue-native/test-staged-dependency-payload.sh").resolve(strict=True)

with tempfile.TemporaryDirectory(prefix="weaver-verify-dependencies-") as temporary:
    evidence = Path(temporary) / "evidence"
    subprocess.run([oracle, "--stock-only", "--evidence", evidence], check=True, timeout=120)
    cases = json.loads((evidence / "result.json").read_text())["cases"]
    published = "compatible-version-conflict-published"
    original = Path("crates/weaver_resolver/data") / published / "registry_a_published"
    published_providers = evidence / published / "providers"
    shutil.copytree(original, published_providers / original.name)
    shutil.copytree(
        evidence / "compatible-version-conflict/providers/registry_c_v1_1",
        published_providers / "registry_c_v1_1",
    )
    assert cases[published]["stockPayloads"] == cases["compatible-version-conflict"]["stockPayloads"]
    for name in ("transitive-provenance", "compatible-version-conflict", published):
        directory = evidence / name
        row = cases[name]
        policy = directory / "config.toml"
        policy.touch()
        request = directory / "request.json"
        providers = [{"manifest": f"providers/{path.name}/manifest.yaml",
                      "wire": f"providers/{path.name}/resolved.yaml"}
                     for path in sorted((directory / "providers").iterdir())]
        plan = {
            "root_manifest": "stock/package/manifest.yaml",
            "providers": providers,
            "symbols": [item["binding"]["symbol"] for item in row["stockPayloads"]],
        }

        def invoke(model, error=None):
            request.write_text(json.dumps(model), encoding="utf-8")
            proc = subprocess.run(
                [candidate, "--quiet", "--config", policy, "registry", "verify-dependencies",
                 "--request", request, "--diagnostic-format", "json"],
                cwd=directory, capture_output=True, timeout=30,
                env={**os.environ, "CUE_REGISTRY": "none"},
            )
            if error is not None:
                assert proc.returncode != 0 and not proc.stdout, proc
                assert error.encode() in proc.stderr, proc
                return None
            assert proc.returncode == 0 and not proc.stderr, proc
            return json.loads(proc.stdout)

        if name == published:
            # Authentic A's resolved wire refers to older C, but its manifest
            # has no such authored edge. The independent old C pair exists;
            # it must not turn that historical observation into a direct edge.
            invoke(plan, "staged wire closure differs")
            continue

        result = invoke(plan)
        assert result["symbols"] == row["stockPayloads"], result
        assert result["graph"]["direct"] == row["stock"]["direct"], result
        assert result["graph"]["closure"] == row["stock"]["closure"], result
        reversed_plan = {**plan, "providers": list(reversed(providers))}
        assert result == invoke(reversed_plan), reversed_plan
        invoke({**plan, "symbols": []}, "MinItems")
        invoke({**plan, "root_manifest": "../result.json"}, "below the request directory")
        bad = copy.deepcopy(plan)
        bad["providers"][0]["wire"] = providers[1]["wire"]
        invoke(bad, "repeated artifact path")

        bad = copy.deepcopy(plan)
        missing = bad["providers"].pop()["wire"]
        invoke(bad, "staged package set must match exact authored dependency closure")
        assert (directory / missing).is_file(), "a refused report changed an input"
        wrong = Path("bad-root.yaml")
        root_bytes = (directory / plan["root_manifest"]).read_bytes()
        (directory / wrong).write_bytes(root_bytes.replace(b"manifest/2.0", b"manifest/1.0"))
        invoke({**plan, "root_manifest": str(wrong)}, "file_format")

        # The artifact request is not permission to follow local symlinks,
        # including an intermediate directory that points inside the tree.
        (directory / "alias.yaml").symlink_to(plan["root_manifest"])
        (directory / "alias").symlink_to("stock/package", target_is_directory=True)
        for alias in ("alias.yaml", "alias/manifest.yaml"):
            invoke({**plan, "root_manifest": alias}, "without symlinks")

        (directory / "duplicate-key.yaml").write_bytes(root_bytes + b"\nfile_format: manifest/2.0\n")
        invoke({**plan, "root_manifest": "duplicate-key.yaml"}, "duplicate")
        (directory / "multiple-documents.yaml").write_bytes(root_bytes + b"\n---\n" + root_bytes)
        invoke({**plan, "root_manifest": "multiple-documents.yaml"}, "multiple-documents")

        # Independent manifests may not be supplied twice under different paths.
        duplicate = directory / "duplicate"
        shutil.copytree(directory / Path(providers[0]["wire"]).parent, duplicate)
        repeated_owner = {"manifest": "duplicate/manifest.yaml", "wire": "duplicate/resolved.yaml"}
        invoke({**plan, "providers": [*providers, repeated_owner]}, "duplicate exact manifest owner")

        if name == "compatible-version-conflict":
            staged = json.loads((directory / "staged-input.json").read_text())
            winner = staged["stagedDependencyWire"]["https://example.com/c/1.2.0"]
            assert winner["registry"]["metrics"], winner
            winner["registry"]["metrics"].clear()
            # JSON is valid YAML and retains exact integer literal semantics.
            modified = directory / "selected-without-metric.yaml"
            modified.write_text(json.dumps(winner), encoding="utf-8")
            changed = copy.deepcopy(plan)
            for provider in changed["providers"]:
                if "registry_c_v1_2" in provider["wire"]:
                    provider["wire"] = modified.name
            invoke(changed, "selected staged owner has no unique symbol")

print("Native verify-dependencies matches stock on transitive and upgraded diamond payloads.")
PY
