#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
exec python3 - "${CUE:-cue}" "${WEAVER:-weaver}" <<'PY'
import copy
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


def url(path, version="1.0.0"):
    return f"https://example.test/{path}/{version}"


stock = Path(shutil.which(sys.argv[2])).resolve(strict=True)
with stock.open("rb") as stream:
    stock_hash = hashlib.file_digest(stream, "sha256").hexdigest()
assert stock_hash == (
    "480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba"
), "expected pinned stock Weaver 0.29.0"


root, a, b, old, new, leaf = (
    url("root"), url("a"), url("b"), url("c", "1.9.2"), url("c", "1.10.0"), url("leaf")
)


def package(owner, direct=(), wire=None):
    return {
        "manifest": {"schema_url": owner, "dependencies": list(direct)},
        "wire": {"schema_url": owner, "dependencies": list(direct if wire is None else wire)},
    }


seed = {
    "root_schema_url": root,
    "direct": [a, b],
    "packages": {
        a: package(a, [old], [leaf, old]),
        b: package(b, [new], [new, leaf]),
        old: package(old, [leaf]),
        new: package(new, [leaf]),
        leaf: package(leaf),
    },
}


with tempfile.TemporaryDirectory(prefix="weaver-staged-graph-") as scratch:
    path = Path(scratch) / "headers.cue"
    command = [sys.argv[1], "export", "cue-native/registry.cue",
               "cue-native/staged-dependency-graph.cue", str(path),
               "-e", "stagedDependencyGraph"]

    def invoke(model, error=None):
        # Use export directly: refusal must not depend on an external vet
        # step or write bytes for half of a graph.
        path.write_text("package registry\nstagedDependencyGraphInput: "
                        + json.dumps(model) + "\n", encoding="utf-8")
        proc = subprocess.run(command, capture_output=True, text=True, timeout=45)
        if error is not None:
            assert proc.returncode == 1 and not proc.stdout and error in proc.stderr, proc
        else:
            assert proc.returncode == 0 and not proc.stderr, proc
            return json.loads(proc.stdout)

    result = invoke(seed)
    expected = {
        "root_schema_url": root,
        "direct": [a, b],
        "observed": {root: [a, b], a: [old], b: [new], old: [leaf],
                     new: [leaf], leaf: []},
        "selected_by_family": {p.rsplit("/", 1)[0]: p for p in [a, b, new, leaf]},
        "closure": sorted([a, b, new, leaf]),
        "original_closure": sorted([a, b, new, old, leaf]),
    }
    assert result == expected, result
    reversed_root = copy.deepcopy(seed)
    reversed_root["direct"].reverse()
    expected["direct"].reverse()
    expected["observed"][root].reverse()
    assert invoke(reversed_root) == expected
    assert invoke({"root_schema_url": root, "direct": [], "packages": {}}) == {
        "root_schema_url": root, "direct": [], "observed": {root: []},
        "selected_by_family": {}, "closure": [], "original_closure": [],
    }

    for key in ("root_schema_url", "direct", "packages"):
        bad = copy.deepcopy(seed)
        del bad[key]
        invoke(bad, "required field missing")
    bad = copy.deepcopy(seed)
    bad["packages"][a]["manifest"]["schema_url"] = b
    invoke(bad, "staged package owner does not match manifest and wire")
    bad = copy.deepcopy(seed)
    bad["packages"][a]["wire"]["schema_url"] = b
    invoke(bad, "staged package owner does not match manifest and wire")
    bad = copy.deepcopy(seed)
    del bad["packages"][a]["manifest"]["schema_url"]
    invoke(bad, "required field missing")
    bad = copy.deepcopy(seed)
    del bad["packages"][a]["wire"]["dependencies"]
    invoke(bad, "required field missing")
    bad = copy.deepcopy(seed)
    bad["packages"][a]["wire"]["dependencies"] = [new, leaf]
    invoke(bad, "wire closure differs from witnessed selection")
    bad = copy.deepcopy(seed)
    del bad["packages"][old]
    invoke(bad, "staged package set must match exact authored dependency closure")
    bad = copy.deepcopy(seed)
    bad["packages"][url("unused")] = package(url("unused"))
    invoke(bad, "staged package set must match exact authored dependency closure")
    bad = copy.deepcopy(seed)
    bad["packages"][old]["manifest"]["dependencies"] = [a]
    invoke(bad, "circular dependency")
    bad = copy.deepcopy(seed)
    incompatible = url("c", "2.0.0")
    bad["packages"].pop(new)
    bad["packages"][incompatible] = package(incompatible, [leaf])
    bad["packages"][b] = package(b, [incompatible], [incompatible, leaf])
    invoke(bad, "incompatible dependency majors")
    bad = copy.deepcopy(seed)
    alias = new.replace("https://", "http://")
    bad["packages"][alias] = package(alias)
    bad["direct"].append(alias)
    invoke(bad, "unsupported dependency URL scheme aliases")

    # Deep linear path, with independent wire evidence at every hop.
    def chain(count):
        deps = [url(f"n{i}") for i in range(count)]
        return {"root_schema_url": root, "direct": [deps[0]], "packages": {
            owner: package(owner, deps[i+1:i+2], deps[i+1:])
            for i, owner in enumerate(deps)
        }}

    assert len(invoke(chain(9))["closure"]) == 9
    invoke(chain(10), "exceeds ten registry nodes")


    # The package/header adapter stays a test here; it does not invent
    # authored edges from a selected wire closure. For actual complete stock
    # documents, both schemas define omitted dependencies as an empty list.
    # The staged CUE contract itself still requires explicit arrays.
    package_dir = Path(scratch) / "stock"
    package_dir.mkdir()
    config = package_dir / "weaver.toml"
    config.touch()
    resolver = Path("crates/weaver_resolver").resolve(strict=True)

    def stock_headers(fixture, registry, lane):
        target = package_dir / f"{fixture}-{lane}"
        proc = subprocess.run(
            [str(stock), "--quiet", "--config", str(config), "registry", "package", "--v2",
             "--skip-policies", "-r", f"data/{fixture}/{registry}", "--resolved-registry-uri",
             "resolved.yaml", "-o", str(target)],
            cwd=resolver, capture_output=True, timeout=30,
        )
        assert proc.returncode == 0 and not proc.stdout, proc
        manifest, wire = (
            json.loads(subprocess.check_output([sys.argv[1], "export", str(target / f)]))
            for f in ("manifest.yaml", "resolved.yaml")
        )
        assert manifest["file_format"] == "manifest/2.0"
        assert wire["file_format"] == "resolved/2.0"
        return {
            "manifest": {
                "schema_url": manifest["schema_url"],
                "dependencies": [v["schema_url"] for v in manifest.get("dependencies", [])],
            },
            "wire": {
                "schema_url": wire["schema_url"],
                "dependencies": wire.get("dependencies", []),
            },
        }

    for fixture, paths, superseded in [
        ("transitive-provenance", ("base", "middle"), False),
        ("compatible-version-conflict",
         ("registry_a", "registry_b", "registry_c_v1_1", "registry_c_v1_2"), True),
    ]:
        closure = {}
        for i, registry in enumerate(paths):
            headers = stock_headers(fixture, registry, i)
            owner = headers["manifest"]["schema_url"]
            assert owner not in closure
            closure[owner] = headers
        main = stock_headers(fixture, "main/registry", "root")
        staged = invoke({
            "root_schema_url": main["manifest"]["schema_url"],
            "direct": main["manifest"]["dependencies"], "packages": closure,
        })
        assert staged["direct"] == main["manifest"]["dependencies"]
        assert staged["closure"] == main["wire"]["dependencies"]
        assert staged["original_closure"] == sorted(closure)
        extras = set(staged["original_closure"]) - set(staged["closure"])
        if superseded:
            assert extras == {"https://example.com/c/1.1.0"}, extras
        else:
            assert not extras, extras

print("Staged CUE graph verified exact owners, ordered edges, supersession and fail-closed evidence.")
PY
