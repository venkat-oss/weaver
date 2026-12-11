#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Qualify stock-compatibility on the complete pinned OTel SemConv 1.40 model."""

import argparse
from collections import Counter
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tarfile
from tempfile import TemporaryDirectory

REVISION = "7fe537301d17919af7d7eb65b32e9be35da2c497"
TREE = "05a67b5cf42f44deeea293450ec12c0edc0d5706"
STOCK = "480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba"
V1_STDOUT = "95475cef82b0e75abbab1bf7a6a5e9309151ca484fe816f6390ccfed69d32127"
V2_STDERR = "1f6164c19b0ffba947504eeaa90c51088b328223bb1d4a0a6f59136c9919e449"
GROUPS = {"attribute_group": 239, "entity": 59, "event": 24, "metric": 498, "span": 68}
ROOT = Path(__file__).resolve().parent.parent


def require(condition, message):
    if not condition:
        raise ValueError(message)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def file_sha(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def git(repo, *args):
    return subprocess.check_output(["git", "-C", str(repo), *args]).decode().strip()


def executable(name):
    found = shutil.which(name)
    if found is None:
        raise ValueError(f"cannot execute {name}")
    return Path(found).resolve(strict=True)


def model_tree(root):
    return {
        path.relative_to(root).as_posix(): file_sha(path)
        for path in sorted(root.rglob("*"))
        if path.is_file()
    }


def resolve(binary, model, config, lane, evidence):
    result = {}
    for version in ("v1", "v2"):
        args = [str(binary), "--quiet", "--config", config.name, "registry", "resolve",
                "--skip-policies", f"--v2={'true' if version == 'v2' else 'false'}",
                "-r", model.name, "--format", "json", "--diagnostic-format", "json"]
        # Provide the same literal relative model path to both binaries. The
        # registry URL and per-group provenance paths are part of exact output,
        # not fields to strip or normalize after the call.
        env = {key: value for key, value in os.environ.items() if not key.startswith("WEAVER_")}
        proc = subprocess.run(args, cwd=config.parent, env=env, capture_output=True,
                              timeout=90, check=False)
        for name, data in (("stdout", proc.stdout), ("stderr", proc.stderr)):
            (evidence / f"{lane}-{version}.{name}").write_bytes(data)
        result[version] = {"exit": proc.returncode, "stdoutSha256": sha(proc.stdout),
                           "stderrSha256": sha(proc.stderr)}
        if version == "v1":
            require(proc.returncode == 0 and not proc.stderr, f"{lane} V1 failed")
            document = json.loads(proc.stdout)
            require(sha(proc.stdout) == V1_STDOUT, f"{lane} V1 wire bytes changed")
            require(Counter(group["type"] for group in document["groups"]) == GROUPS,
                    f"{lane} V1 group inventory changed")
        else:
            require(proc.returncode == 1 and not proc.stdout, f"{lane} V2 should refuse")
            document = json.loads(proc.stderr)
            require(sha(proc.stderr) == V2_STDERR and len(document) == 1,
                    f"{lane} V2 diagnostic changed")
    return result


def native_ingress(cue, model, evidence):
    """Exercise all original definitions, including the two .yml files."""
    paths = sorted(path.relative_to(model.parent).as_posix() for path in model.rglob("*")
                   if path.is_file() and path.suffix in {".yaml", ".yml"})
    require(len(paths) == 242 and sum(path.endswith(".yml") for path in paths) == 2,
            "native denominator must contain all 242 original YAML definitions")
    script = ROOT / "cue-native" / "import-mixed.sh"
    before = file_sha(cue)
    version = subprocess.check_output([str(cue), "version"], text=True, timeout=10)
    require(version.splitlines()[0] == "cue version v0.17.1", "wrong pinned CUE version")
    env = {key: value for key, value in os.environ.items() if not key.startswith("WEAVER_")}
    env.update(CUE=str(cue), GOMAXPROCS="2")
    proc = subprocess.run([str(script), "--with-sources", *paths], cwd=model.parent,
                          env=env, capture_output=True, timeout=120, check=False)
    (evidence / "native-ingress.stdout").write_bytes(proc.stdout)
    (evidence / "native-ingress.stderr").write_bytes(proc.stderr)
    require(file_sha(cue) == before, "CUE executable changed during qualification")
    if proc.returncode == 0:
        require(proc.stdout.startswith(b"package registry\n"), "missing native ingress result")
        status = "accepted-ingress-only"
    else:
        require(proc.returncode == 1 and not proc.stdout
                and proc.stderr.startswith(b"V1/V2 typed source normalization refused.\n")
                and re.search(rb"/source-[0-9]{6}\.cue:[0-9,]+:[0-9,]+", proc.stderr),
                "native ingress did not produce a clean typed source-stage rejection tied to input")
        status = "refused-at-typed-ingress"
    return {"status": status, "exit": proc.returncode, "definitions": paths,
            "cueSha256": before, "scriptSha256": file_sha(script),
            "stdoutSha256": sha(proc.stdout), "stderrSha256": sha(proc.stderr)}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("semconv", type=Path, help="checkout containing pinned v1.40.0 Git objects")
    parser.add_argument("evidence", type=Path, help="new artifact directory outside both checkouts")
    parser.add_argument("--stock", type=executable, required=True)
    parser.add_argument("--candidate", type=executable,
                        help="optional actual CLI, exercised in legacy compatibility mode")
    parser.add_argument("--cue", type=executable,
                        help="also attempt original whole-tree CUE ingress with pinned CUE")
    args = parser.parse_args()
    semconv = args.semconv.resolve(strict=True)
    evidence = args.evidence.resolve()
    require(not evidence.is_relative_to(ROOT) and not evidence.is_relative_to(semconv),
            "evidence must be outside both checkouts")
    require(git(semconv, "rev-parse", f"{REVISION}^{{tree}}") == TREE, "wrong downstream tree")
    require(file_sha(args.stock) == STOCK, "wrong pinned stock executable bytes")
    lanes = {"stock": args.stock}
    if args.candidate:
        lanes["candidateLegacy"] = args.candidate
    evidence.mkdir()
    with TemporaryDirectory(prefix="weaver-downstream-v1-") as directory:
        scratch = Path(directory)
        config = scratch / "weaver.toml"
        config.touch()
        archive = scratch / "model.tar"
        with archive.open("wb") as stream:
            subprocess.run(["git", "-C", str(semconv), "archive", REVISION, "model"],
                           stdout=stream, check=True)
        with tarfile.open(archive) as bundle:
            bundle.extractall(scratch, filter="data")
        model = scratch / "model"
        before = model_tree(model)
        require(len(before) == 244, "expected complete downstream model tree (244 files)")
        runs = {}
        for lane, binary in lanes.items():
            digest = file_sha(binary)
            cases = resolve(binary, model, config, lane, evidence)
            require(file_sha(binary) == digest, f"{lane} executable changed during qualification")
            runs[lane] = {"sha256": digest, "cases": cases}
        ingress = native_ingress(args.cue, model, evidence) if args.cue else None
        require(before == model_tree(model), "downstream model tree changed during qualification")
        if args.candidate:
            require(runs["stock"]["cases"] == runs["candidateLegacy"]["cases"],
                    "candidate legacy differs from stock")
        summary = {"revision": REVISION, "tree": TREE, "modelArchiveSha256": file_sha(archive),
                   "modelFiles": len(before), "v1GroupCounts": GROUPS, "lanes": runs,
                   "nativeCueIngress": ingress, "nativeCueParity": "not-tested"}
        (evidence / "result.json").write_text(json.dumps(summary, indent=2) + "\n")
    print(f"Verified {', '.join(lanes)}: complete V1 resolves 888 groups, V2 refuses exactly.")
    if ingress:
        print(f"Native full-tree ingress: {ingress['status']}; no publication parity credited.")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, subprocess.SubprocessError, tarfile.TarError) as error:
        sys.exit(f"Downstream V1 qualification failed: {error}")
