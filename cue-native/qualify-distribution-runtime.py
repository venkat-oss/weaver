#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Exercise a pinned prebuilt Weaver/CUE pair on a POSIX host with isolated PATH."""

import argparse
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory

CUE_VERSION = "cue version v0.17.1"
SOURCE = b'''package registry
publication: {
    schema_url: "https://example.test/artifact/1.0.0"
    description: "Isolated artifact qualification."
    stability: "stable"
}
registry: {
    attributes: "artifact.retries": {
        type: "int"
        stability: "stable"
        brief: "Retry count."
        examples: [9007199254740993]
    }
    metrics: "artifact.mode": {
        brief: "Artifact mode."
        stability: "stable"
        requirement_level: "opt_in"
        instrument: "gauge"
        unit: "1"
        attributes: "artifact.retries": requirement_level: "required"
    }
}
'''
# No substitute or internet installation is allowed. The deliberately failing
# executable distinguishes a present-but-incompatible command from ENOENT.
BAD_CUE = b'''#!/bin/sh
if [ "$1" != export ]; then
    printf '%s\n' 'unexpected CUE prepublication subcommand' >&2
    exit 45
fi
printf '%s\n' 'qualification: staged executable cannot evaluate CUE' >&2
exit 42
'''
BAD_ERROR = ("cue export failed (exit status: 42): "
             "qualification: staged executable cannot evaluate CUE")
SCHEMA = "https://example.test/artifact/1.0.0"


def require(ok, message):
    if not ok:
        raise ValueError(message)


def file_sha(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def data_sha(data):
    return hashlib.sha256(data).hexdigest()


def stage(path, digest, destination):
    path = path.resolve(strict=True)
    require(path.is_file() and file_sha(path) == digest, f"wrong input artifact: {path}")
    shutil.copy2(path, destination)
    require(file_sha(destination) == digest, f"staging changed {destination.name}")
    return path


def qualify(args, root):
    work = root / "work"
    work.mkdir()
    home = root / "home"
    home.mkdir()
    temporary = root / "tmp"
    temporary.mkdir()
    host_bin = root / "host"
    host_bin.mkdir()
    runtime_path = {}
    for name in ("missing", "incompatible", "pinned"):
        runtime_path[name] = root / name
        runtime_path[name].mkdir()
    weaver = host_bin / "weaver"
    cue = runtime_path["pinned"] / "cue"
    candidate_source = stage(args.candidate, args.candidate_sha256, weaver)
    cue_source = stage(args.cue, args.cue_sha256, cue)
    incompatible = runtime_path["incompatible"] / "cue"
    incompatible.write_bytes(BAD_CUE)
    incompatible.chmod(0o700)

    (work / "weaver.toml").write_bytes(b"# Isolated configuration.\n")
    (work / "registry.cue").write_bytes(SOURCE)
    base_env = {
        "HOME": str(home), "XDG_CONFIG_HOME": str(home), "TMPDIR": str(temporary),
        "GOMAXPROCS": "2", "NO_COLOR": "1",
    }
    records = []

    def run(label, program, lane, argv, expected):
        env = {**base_env, "PATH": str(runtime_path[lane])}
        result = subprocess.run([str(program), *map(str, argv)], cwd=work, env=env,
                                capture_output=True, timeout=60, check=False)
        for stream in ("stdout", "stderr"):
            (args.evidence / f"{label}.{stream}").write_bytes(getattr(result, stream))
        records.append({"case": label, "command": Path(program).name, "argv": argv, "path": lane,
                        "exit": result.returncode, "stdoutSha256": data_sha(result.stdout),
                        "stderrSha256": data_sha(result.stderr)})
        require(result.returncode == expected, f"{label}: expected {expected}, got "
                f"{result.returncode}: {result.stderr[-2000:]!r}")
        return result

    version = run("weaver-version", weaver, "missing", ["--version"], 0)
    require(version.stdout.startswith(b"weaver ") and not version.stderr,
            "staged candidate is not Weaver")
    runtime_version = run("cue-version", cue, "pinned", ["version"], 0)
    require(runtime_version.stdout.decode().splitlines()[0] == CUE_VERSION
            and not runtime_version.stderr, f"expected {CUE_VERSION}")
    package = ["--quiet", "--config", "weaver.toml", "registry", "package",
               "--v2", "--skip-policies", "--cue-file", "registry.cue",
               "--diagnostic-format", "json", "--resolved-registry-uri", "resolved.yaml", "-o"]

    def fail(lane, output, label, message):
        proc = run(label, weaver, lane, [*package, output], 1)
        require(not proc.stdout, f"{label}: refusal shouldn't write stdout")
        data = json.loads(proc.stderr)
        require(isinstance(data, list) and len(data) == 1
                and message in data[0]["error"]["Config"]["error"],
                f"{label}: refusal must identify the exact runtime fault")

    def state(directory):
        return {
            path.name: (path.read_bytes(), path.stat().st_ino, path.stat().st_mtime_ns)
            for path in directory.iterdir()
        }

    for lane, diagnostic in [("missing", "could not run cue on PATH"), ("incompatible", BAD_ERROR)]:
        fail(lane, "rejected", lane + "-fresh", diagnostic)
        require(not (work / "rejected").exists(), f"{lane}: unexpectedly created output")
        existing = work / "existing"
        existing.mkdir()
        for file in ("resolved.yaml", "manifest.yaml"):
            (existing / file).write_text(f"do not replace {file}\n", encoding="utf-8")
        before = state(existing)
        fail(lane, "existing", lane + "-no-clobber", diagnostic)
        require(state(existing) == before, f"{lane}: modified existing output")
        shutil.rmtree(existing)

    result = run("package", weaver, "pinned", [*package, "published"], 0)
    require(not result.stdout and not result.stderr, "unexpected successful package diagnostics")
    published = work / "published"
    require({p.name for p in published.iterdir()} == {"manifest.yaml", "resolved.yaml"},
            "unexpected successful package file set")
    manifest = json.loads(run("decode-manifest", cue, "pinned",
                              ["export", "published/manifest.yaml"], 0).stdout)
    resolved = json.loads(run("decode-package", cue, "pinned",
                              ["export", "published/resolved.yaml"], 0).stdout)
    require(manifest["schema_url"] == resolved["schema_url"] == SCHEMA
            and manifest["resolved_registry_uri"] == "resolved.yaml"
            and manifest["description"] == "Isolated artifact qualification.",
            "incorrect published identity/manifest")
    metric, = resolved["registry"]["metrics"]
    binding, = metric["attributes"]
    attribute = resolved["attribute_catalog"][binding["base"]]
    require(metric["name"] == "artifact.mode" and metric["instrument"] == "gauge"
            and binding["requirement_level"] == "required"
            and attribute["key"] == "artifact.retries"
            and attribute["examples"] == [9007199254740993], "incorrect published typed metric")
    require(file_sha(weaver) == file_sha(candidate_source) == args.candidate_sha256
            and file_sha(cue) == file_sha(cue_source) == args.cue_sha256,
            "input artifact drift during qualification")
    require((work / "registry.cue").read_bytes() == SOURCE and not list(temporary.iterdir()),
            "authored source drift or leaked runtime scratch artifacts")
    return {"candidateVersion": version.stdout.decode().strip(),
            "candidateSha256": args.candidate_sha256, "cueVersion": CUE_VERSION,
            "cueSha256": args.cue_sha256, "authoredSourceSha256": data_sha(SOURCE),
            "incompatibleFixtureSha256": data_sha(BAD_CUE), "cases": records,
            "package": {p.name: file_sha(p) for p in published.iterdir()},
            "scope": "host artifact execution; not release, installer, Docker, or minimum CUE version proof"}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--candidate", type=Path, required=True)
    parser.add_argument("--candidate-sha256", required=True)
    parser.add_argument("--cue", type=Path, required=True)
    parser.add_argument("--cue-sha256", required=True, help="platform-specific pinned CUE bytes")
    parser.add_argument("evidence", type=Path, help="new directory for raw streams and receipt")
    args = parser.parse_args()
    args.evidence = args.evidence.resolve()
    args.evidence.mkdir()
    with TemporaryDirectory(prefix="weaver-distribution-runtime-") as scratch:
        receipt = qualify(args, Path(scratch))
    (args.evidence / "result.json").write_text(json.dumps(receipt, indent=2) + "\n", encoding="utf-8")
    print("Verified pinned artifacts, missing and incompatible runtime no-clobber, and a valid package.")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        raise SystemExit(f"Distribution runtime qualification failed: {error}") from error
