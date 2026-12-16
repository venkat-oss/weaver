#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Run existing exact release gates against the Bazel-built Weaver."""

import hashlib
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
from runpy import run_path

from python.runfiles import runfiles

EXCLUSIVE = (
    "test-serve-cli.sh", "test-v1-db-deprecation-provenance.sh",
    "test-v1-db-helper-sampling.sh", "test-v1-genai-span-extends.sh",
    "test-v1-mcp-helper-note-inheritance.sh", "test-v1-metric-deprecation.sh",
    "test-v1-oracle-release-candidate-span.sh", "test-v1-private-helper-extends.sh",
)
RESTRICTED = (
    "test-attribute-provider-direct-leaf.sh", "test-attribute-provider-shared-leaf.sh",
    "test-attribute-upgrade.sh", "test-code-location-evolution.sh",
    "test-event-parent-upgrade-oracle.sh", "test-group-upgrade-oracle.sh",
    "test-mixed-relay-shared-leaf.sh", "test-shared-leaf-diamond.sh",
    "test-shared-leaf-diamond-attribute.sh", "test-shared-leaf-diamond-two-attributes.sh",
    "test-staged-dependency-graph.sh", "test-v1-gen-ai-event-body-preview.sh",
)


def inp(name):
    value = os.environ.get(name, "")
    if not Path(value).is_absolute():
        raise SystemExit(f"Set {name} to an absolute path.")
    return Path(value).resolve(strict=True)


def restricted(source, runner, candidate, stock, cue, packages, semconv, scratch, evidence, env):
    verify = run_path(str(runner))
    sha = verify["sha"]
    predecessor = inp("WEAVER_ALL_OFF_PREDECESSOR")
    predecessor_cue = inp("WEAVER_ALL_OFF_PREDECESSOR_CUE")
    paths = {"candidate": candidate, "stock": stock, "cue": cue,
             "predecessor": predecessor, "predecessorCue": predecessor_cue}
    hashes = {key: sha(path) for key, path in paths.items()}
    if hashes["candidate"] == hashes["predecessor"]:
        raise SystemExit("Pass a distinct same-role all-off predecessor.")
    snapshot = verify["source_state"]()
    fixtures = [(packages, scratch / "packages", verify["PINNED_PACKAGES"]),
                (semconv, scratch / "semconv", verify["PINNED_SEMCONV_V140"])]
    trees = {target.name: verify["pinned_checkout"](checkout, target, pin)
             for checkout, target, pin in fixtures}
    common = dict(env, CUE=str(cue), WEAVER=str(stock), WEAVER_CLI=str(candidate),
                  WEAVER_PACKAGES=str(fixtures[0][1]), WEAVER_SEMCONV_V140=str(fixtures[1][1]))
    shell_env = dict(common, WEAVER_DIAMOND_NATIVE_TEST="1", WEAVER_CODE_LOCATION_EVOLUTION_CLI="1")
    cwd = source / "cue-native"
    evidence.mkdir()
    rows = []

    def run_case(script, args, deadline, case_env):
        log = evidence / f"{script.name}.log"
        with log.open("wb") as out:
            proc = subprocess.Popen(args, cwd=source, env=case_env, stdout=out,
                                    stderr=subprocess.STDOUT, start_new_session=True)
            try:
                status = proc.wait(timeout=deadline)
            except subprocess.TimeoutExpired:
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                proc.wait()
                status = 124
        rows.append({"scenario": script.name, "status": status,
                     "scriptSha256": sha(script), "logSha256": sha(log)})
        print(f"{script.name}: {status}", flush=True)

    for name in RESTRICTED:
        script = cwd / name
        run_case(script, [str(script)], 600, shell_env)
    span = cwd / "testdata/serve-oracle/verify-span-sampling-keys.py"
    run_case(span, [sys.executable, str(span), str(stock), str(cue), "--candidate", str(candidate),
                    "--same-role-predecessor", str(predecessor),
                    "--same-role-predecessor-cue", str(predecessor_cue)], 500, common)
    drift = (verify["source_state"]() != snapshot
             or any(sha(path) != hashes[key] for key, path in paths.items())
             or any(verify["oracle_drift"](target, pin) for _, target, pin in fixtures))
    passed = 0 if drift else sum(row["status"] == 0 for row in rows)
    rev, dirty, source_hash = snapshot
    receipt = {"profile": "all-off", "source": rev, "dirty": dirty,
               "sourceStateSha256": source_hash, "inputDrift": drift,
               "binarySha256": hashes, "oracleTrees": trees, "cases": rows,
               "verifiedScenarioCount": passed}
    (evidence / "result.json").write_text(json.dumps(receipt, indent=2) + "\n")
    return int(passed != 13)


def main():
    resolver = runfiles.Create()
    if resolver is None:
        raise SystemExit("Launch this release gate through Bazel.")
    profile, *keys = sys.argv[1:]
    candidate, stock, cue, bound = (Path(resolver.Rlocation(key)).absolute() for key in keys)
    source = inp("WEAVER_SOURCE_ROOT")
    packages = inp("WEAVER_PACKAGES")
    semconv = inp("WEAVER_SEMCONV_V140")
    runner = source / "cue-native/qualify-shell-scenarios.py"
    if bound.resolve() != runner.resolve() or bound.read_bytes() != runner.read_bytes():
        raise SystemExit("WEAVER_SOURCE_ROOT must name this Bazel workspace.")
    if profile not in {"default", "all-off"}:
        raise SystemExit(f"Unknown release profile: {profile}")
    if len(list((source / "cue-native").glob("test*.sh"))) != 236:
        raise SystemExit("The release inventory must contain exactly 236 shell scenarios.")
    evidence = Path(os.environ["TEST_UNDECLARED_OUTPUTS_DIR"]) / f"release-shell-{profile}"
    with tempfile.TemporaryDirectory(dir=os.environ["TEST_TMPDIR"]) as directory:
        scratch = Path(directory)
        tools = scratch / "bin"
        tools.mkdir()
        (tools / "python3").symlink_to(Path(sys.executable).absolute())
        env = {
            "HOME": str(scratch), "PATH": f"{tools}:{cue.parent}:/usr/bin:/bin",
            "TMPDIR": str(scratch), "XDG_CACHE_HOME": str(scratch / "cache"),
            "XDG_CONFIG_HOME": str(scratch / "config"), "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_TERMINAL_PROMPT": "0", "LC_ALL": "C", "TZ": "UTC", "NO_COLOR": "1",
            "CUE_REGISTRY": "none", "CUE_CACHE_DIR": str(scratch / "cue-cache"),
            "PYTHONDONTWRITEBYTECODE": "1", "GOMAXPROCS": "2",
            "GOMEMLIMIT": "1500MiB", "RAYON_NUM_THREADS": "2",
        }
        if profile == "all-off":
            return restricted(source, runner, candidate, stock, cue, packages, semconv, scratch, evidence, env)
        args = [sys.executable, str(runner), "--candidate", str(candidate), "--stock", str(stock),
                "--cue", str(cue), "--packages", str(packages), "--semconv-v140", str(semconv),
                "--jobs", "2", "--timeout-seconds", "600",
                "--exclusive-cue-memory-mib", "3000"]
        for script in EXCLUSIVE:
            args.extend(("--exclusive-scenario", script))
        if status := subprocess.call([*args, str(evidence)], cwd=source, env=env):
            return status
    receipt = json.loads((evidence / "result.json").read_text())
    with candidate.open("rb") as stream:
        digest = hashlib.file_digest(stream, "sha256").hexdigest()
    if receipt["inputDrift"] or receipt["verifiedScenarioCount"] != 236 or receipt["candidateSha256"] != digest:
        raise SystemExit("Release evidence does not match a complete, unchanged run.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
