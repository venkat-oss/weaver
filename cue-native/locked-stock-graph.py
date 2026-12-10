#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Lock stock and candidate-legacy graph package evidence, not native parity."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parent.parent
SOURCE = ROOT / "crates/weaver_resolver/data"
STOCK = "480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba"
LOCKED_INPUTS = {
    "compatible-version-conflict":
        ("main/registry", "5859b237be242dd41f4c9cd81d62a62417b1d18ca9d2ee377f1eadf61cf06a49"),
    "compatible-version-conflict-published":
        ("main/registry", "fcebf3d24abdb0c8e2f33ae87da06f9d5f155eafec26758e98c1f9e441eeac90"),
    "transitive-provenance":
        ("main/registry", "1f48812c3a0d74a720fe248d8a83e5e65808579379481baf655aa2b38e4f1d52"),
    "incompatible-version-conflict":
        ("main", "d5f7f362b552056fb91530ec40a198d050140e6dba6376b4a414c01a6e85d76a"),
    "circular-registry-test":
        ("registry_a", "6c66b1a38fed0bb596de3e639ada9ffe6831f08346680d5c712e26441fc032ea"),
}
DIAMOND = {
    "manifest.yaml": "246149bc063e4381c6783e2a751f0e83e2a064c9e25661aa6788197e370adda4",
    "resolved.yaml": "0562df601ad00b0230771e1fe378a525071b20943ec29a09fc882c3d53a937ff",
}
TRANSITIVE = {
    "manifest.yaml": "1b8be246877698139310d3fda2d35eb849e2011c8b6d096f9fd9362e102f07a4",
    "resolved.yaml": "137084e7d2d6776303796023d9b5d7daaeadc306fb155ae3e5370627d79ad041",
}
FAILURES = {
    "incompatible-version-conflict": {
        "IncompatibleDependencyVersions": {
            "name": "example.com/c", "version1": "1.0.0", "version2": "2.0.0",
        },
    },
    "circular-registry-test": {
        "CircularDependency": {
            "chain": "example.com/registry_a/schemas → example.com/registry_b/schemas → "
                     "example.com/registry_a/schemas",
            "registry_name": "example.com/registry_a/schemas",
        },
    },
}
STDERR = {
    "compatible-version-conflict": "d91a45bd7f6d2798d7eb5b3415f7578fac3a34941575d1e81bd7ded97462da8a",
    "compatible-version-conflict-published": "27e5a4b5dedda3a7192b320a3b561e6ced273542a4200c8076ccb2019ab3a8cb",
    "transitive-provenance": "5a80648be4805efb47f78cbb3be8bc3f6f88ff501e7c53862be6e8f62fbbe6c2",
    "incompatible-version-conflict": "d9a6e633f4025cf4018bba3bdfa5a14d58730bdcf033518d65bd79e456188627",
    "circular-registry-test": "b076efaaedd02935117d7883f016c4755f8ccdfe6aeb5377bf8ae3856a6ec1b2",
}
ENV = {k: v for k, v in os.environ.items() if not k.startswith("WEAVER_")}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def file_sha(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def executable(name):
    path = shutil.which(name)
    require(path is not None, f"missing executable: {name}")
    return Path(path).resolve(strict=True)


def tree_sha(path):
    digest = hashlib.sha256()
    for f in sorted(path.rglob("*")):
        require(not f.is_symlink(), f"unexpected symlink in fixture: {f}")
        if f.is_file():
            digest.update(f.relative_to(path).as_posix().encode("utf-8"))
            digest.update(b"\0")
            digest.update(bytes.fromhex(file_sha(f)))
    return digest.hexdigest()


def decode(cue, path):
    return json.loads(subprocess.check_output([cue, "export", path], env=ENV, timeout=30))


def package_facts(cue, package, case):
    artifact_sha = {p.name: file_sha(p) for p in package.iterdir()}
    expected = TRANSITIVE if case == "transitive-provenance" else DIAMOND
    require(artifact_sha == expected, f"unexpected package bytes for {case}: {artifact_sha}")
    manifest = decode(cue, package / "manifest.yaml")
    resolved = decode(cue, package / "resolved.yaml")
    direct = [row["schema_url"] for row in manifest["dependencies"]]
    closure = resolved["dependencies"]
    prefix = "https://example.com/"
    require(manifest["schema_url"] == resolved["schema_url"] == prefix + "main/0.1.0",
            f"root publication changed for {case}")
    require(not resolved["registry"]["attributes"] and not resolved["registry"]["attribute_groups"],
            "unbound provider definitions must not become root-public")

    def owner(row):
        index = row["provenance"]["source"]
        require(type(index) is int and 0 <= index < len(closure), f"invalid provenance index: {row}")
        return closure[index]

    catalog = resolved["attribute_catalog"]
    bindings = []
    for kind in ("metrics", "spans"):
        ident = "name" if kind == "metrics" else "type"
        for row in resolved["registry"][kind]:
            attributes = []
            for ref in row["attributes"]:
                index = ref["base"]
                require(type(index) is int and 0 <= index < len(catalog), f"invalid binding: {ref}")
                attr = catalog[index]
                attributes.append({"key": attr["key"], "owner": owner(attr),
                                   "requirement_level": ref["requirement_level"]})
            bindings.append({"kind": kind, "id": row[ident], "owner": owner(row),
                             "attributes": attributes})

    def bound(kind, identifier, family, key):
        url = prefix + family
        return {"kind": kind, "id": identifier, "owner": url,
                "attributes": [{"key": key, "owner": url, "requirement_level": "recommended"}]}

    if case == "transitive-provenance":
        expected_direct = ["middle/0.1.0"]
        expected_closure = ["base/1.0.0", "middle/0.1.0"]
        expected_bindings = [bound("metrics", "base.uptime", "base/1.0.0", "base.host.id")]
    else:
        expected_direct = ["a/0.1.0", "b/0.1.0"]
        expected_closure = expected_direct + ["c/1.2.0"]
        expected_bindings = [bound("metrics", "c.metric.1", "c/1.2.0", "c.attr1"),
                             bound("spans", "c.span.2", "c/1.2.0", "c.attr2")]
    require(direct == [prefix + url for url in expected_direct], f"bad authored edges for {case}")
    require(closure == [prefix + url for url in expected_closure], f"bad selected closure for {case}")
    require(bindings == expected_bindings, f"bad bound owners for {case}: {bindings}")
    return {"direct": direct, "closure": closure, "bindings": bindings,
            "artifactSha256": artifact_sha}


def run_case(binary, cue, work, lane, case, relative, evidence):
    fixture = f"data/{case}/{relative}"
    run_dir = evidence / case / lane
    run_dir.mkdir(parents=True)
    package = run_dir / "package"

    def run(path):
        return subprocess.run(
            [binary, "--quiet", "--config", "weaver.toml", "registry", "package",
             "--v2", "--skip-policies", "--diagnostic-format", "json", "-r", fixture,
             "--resolved-registry-uri", "resolved.yaml", "-o", path],
            cwd=work, env=ENV, capture_output=True, check=False, timeout=60,
        )

    proc = run(package)
    (run_dir / "stdout").write_bytes(proc.stdout)
    (run_dir / "stderr").write_bytes(proc.stderr)
    receipt = {"exit": proc.returncode, "stdoutSha256": sha(proc.stdout),
               "stderrSha256": sha(proc.stderr)}
    require(not proc.stdout, f"{lane}/{case} produced unexpected stdout")
    require(receipt["stderrSha256"] == STDERR[case], f"{lane}/{case} diagnostics changed")
    if case in FAILURES:
        require(proc.returncode == 1 and not package.exists(), f"{lane}/{case} created artifacts")
        diagnostic, = json.loads(proc.stderr)
        require(diagnostic["error"]["Resolver"] == FAILURES[case], f"{lane}/{case} wrong failure")

        package.mkdir()
        files = {p: package / p for p in DIAMOND}
        for name, path in files.items():
            path.write_bytes(f"preexisting {name}".encode())
        before = {n: (p.read_bytes(), p.stat().st_ino, p.stat().st_mtime_ns) for n, p in files.items()}
        repeat = run(package)
        after = {n: (p.read_bytes(), p.stat().st_ino, p.stat().st_mtime_ns) for n, p in files.items()}
        require((repeat.returncode, repeat.stdout, repeat.stderr)
                == (proc.returncode, proc.stdout, proc.stderr), f"{lane}/{case} preexisting diagnostic changed")
        require(before == after and {p.name for p in package.iterdir()} == set(files),
                f"{lane}/{case} modified preexisting artifacts")
        shutil.rmtree(package)
        receipt.update(resolverError=diagnostic["error"]["Resolver"], noArtifact=True, noClobber=True)
    else:
        require(proc.returncode == 0, f"{lane}/{case} did not package")
        receipt.update(package_facts(cue, package, case))
    return receipt


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--evidence", type=Path, help="new directory outside the repository")
    parser.add_argument("--stock-only", action="store_true", help="omit candidate, not native evidence")
    args = parser.parse_args()
    stock = executable(os.environ.get("WEAVER", "weaver"))
    cue = executable(os.environ.get("CUE", "cue"))
    require(file_sha(stock) == STOCK, "stock executable is not pinned Weaver 0.29.0")
    require(subprocess.check_output([cue, "version"], env=ENV, text=True, timeout=10)
            .splitlines()[0] == "cue version v0.17.1", "unexpected CUE version")
    lanes = {"stock": stock}
    if not args.stock_only:
        lanes["candidateLegacy"] = executable(os.environ.get("WEAVER_CLI", "target/debug/weaver"))
    binary_hashes = {lane: file_sha(binary) for lane, binary in lanes.items()}
    cue_hash = file_sha(cue)
    with TemporaryDirectory(prefix="weaver-graph-oracle-") as scratch:
        work = Path(scratch)
        evidence = args.evidence.resolve() if args.evidence else work / "evidence"
        require(not evidence.is_relative_to(ROOT), "evidence must be outside the repository")
        evidence.mkdir()
        (work / "weaver.toml").touch()
        cases = {}
        for case, (relative, expected_sha) in LOCKED_INPUTS.items():
            require(tree_sha(SOURCE / case) == expected_sha, f"locked authentic fixture changed: {case}")
            staged = work / "data" / case
            shutil.copytree(SOURCE / case, staged)
            rows = {lane: run_case(binary, cue, work, lane, case, relative, evidence)
                    for lane, binary in lanes.items()}
            require(tree_sha(staged) == expected_sha, f"staged input changed: {case}")
            if "candidateLegacy" in rows:
                require(rows["stock"] == rows["candidateLegacy"], f"legacy differs from stock: {case}")
            cases[case] = {"inputSha256": expected_sha, **rows}
        require(file_sha(cue) == cue_hash and binary_hashes == {k: file_sha(v) for k, v in lanes.items()},
                "executable changed during evidence capture")
        report = {"schemaVersion": 1, "nativeParity": "not-tested", "cases": cases,
                  "binarySha256": binary_hashes, "cueSha256": cue_hash}
        (evidence / "result.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"Verified 5 pinned graph cases ({', '.join(lanes)}); native parity not tested.")


if __name__ == "__main__":
    main()
