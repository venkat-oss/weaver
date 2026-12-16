#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Record complete, isolated runs of the CUE shell scenarios against explicit binaries."""

import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
import hashlib
import json
import os
import stat
from pathlib import Path
import shutil
import signal
import subprocess
import sys
from tempfile import TemporaryDirectory
from time import monotonic_ns

ROOT = Path(__file__).resolve().parent.parent
PINNED_PACKAGES = "40f160908195fe8042daeaddfdc6e7e2036aa986"
PINNED_CUE = "cue version v0.18.0"
PINNED_SEMCONV_V140 = "7fe537301d17919af7d7eb65b32e9be35da2c497"
MEMORY_HEAVY = {
    "test-otel-association-tree.sh",
    "test-otel-footnotes-snippets.sh",
    "test-otel-snippets-fixture.sh",
}


def run(*argv):
    return subprocess.run(
        argv, cwd=ROOT, check=True, capture_output=True, text=True
    ).stdout.strip()


def pinned_checkout(source, destination, revision):
    run("git", "-c", "core.hooksPath=/dev/null", "clone", "--quiet", "--local",
        "--no-hardlinks", "--no-checkout", str(source), str(destination))
    run("git", "-C", destination, "-c", "core.hooksPath=/dev/null",
        "checkout", "--quiet", "--detach", revision)
    return run("git", "-C", destination, "rev-parse", "HEAD^{tree}")


def oracle_drift(path, revision):
    return (
        run("git", "-C", path, "rev-parse", "HEAD") != revision
        or bool(run("git", "-C", path, "status", "--porcelain",
                    "--untracked-files=all", "--ignored=matching"))
    )


def sha(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def source_state():
    """Bind tracked changes and visible untracked data, not just Git's status letters."""
    def git(*argv):
        return subprocess.run(
            ["git", *argv], cwd=ROOT, check=True, capture_output=True
        ).stdout

    revision = git("rev-parse", "HEAD").decode("ascii").strip()
    status = git("status", "--porcelain=v1", "-z", "--untracked-files=all")
    digest = hashlib.sha256()

    def add(value):
        digest.update(len(value).to_bytes(8, "big"))
        digest.update(value)

    add(revision.encode("ascii"))
    add(status)
    for scope in ((), ("--cached",)):
        add(git("diff", *scope, "--binary", "--no-ext-diff", "--no-textconv", "HEAD", "--"))
    untracked = git("ls-files", "-z", "--others", "--exclude-standard")
    for name in sorted(filter(None, untracked.split(b"\0"))):
        path = ROOT / os.fsdecode(name)
        mode = path.lstat().st_mode
        add(name)
        add(str(mode).encode("ascii"))
        if stat.S_ISLNK(mode):
            add(os.fsencode(os.readlink(path)))
        elif stat.S_ISREG(mode):
            add(bytes.fromhex(sha(path)))
        else:
            raise ValueError(f"unsupported untracked input type: {path}")
    return revision, bool(status), digest.hexdigest()


def executable(name):
    value = shutil.which(name)
    if value is None:
        raise ValueError(f"no executable found: {name}")
    return Path(value).resolve(strict=True)


def collect_scenarios(cases, exclusive, jobs, invoke, record):
    """Report finished cases promptly; retain deterministic final receipt order."""
    result = []

    def timed(path):
        started = monotonic_ns()
        row = invoke(path)
        return row, monotonic_ns() - started

    def complete(row, elapsed):
        result.append(row)
        record({"kind": "case", "elapsedNanoseconds": elapsed, **row})

    with ThreadPoolExecutor(max_workers=jobs) as pool:
        futures = [pool.submit(timed, case) for case in cases if case.name not in exclusive]
        for future in as_completed(futures):
            complete(*future.result())
    # Do not let a large case share memory with any other test child.
    for case in cases:
        if case.name in exclusive:
            complete(*timed(case))
    return sorted(result, key=lambda row: row["scenario"])


def write_progress(stream, record):
    """A complete line is a provisional observation, not a qualification."""
    stream.write(json.dumps(record, separators=(",", ":"), sort_keys=True) + "\n")
    stream.flush()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--stock", required=True, type=executable)
    parser.add_argument("--candidate", required=True, type=executable)
    parser.add_argument("--packages", required=True, type=Path)
    parser.add_argument("--semconv-v140", type=Path,
                        help="local OpenTelemetry semantic conventions checkout containing v1.40.0")
    parser.add_argument("--exclusive-scenario", action="append", default=[], metavar="NAME",
                        help="run an additional named scenario without other shell scenarios active")
    parser.add_argument("--exclusive-cue-memory-mib", type=int, metavar="MIB",
                        help="Go soft memory budget for CUE in serial scenarios only")
    parser.add_argument("--cue", default="cue", type=executable)
    parser.add_argument("--jobs", type=int, default=4)
    parser.add_argument("--timeout-seconds", type=int, default=300,
                        help="maximum duration of each scenario, including its child processes")
    parser.add_argument("evidence", type=Path, help="a new directory")
    args = parser.parse_args()
    if not 1 <= args.jobs <= 32:
        parser.error("--jobs must be between 1 and 32")
    if args.exclusive_cue_memory_mib is not None and not 512 <= args.exclusive_cue_memory_mib <= 4096:
        parser.error("--exclusive-cue-memory-mib must be between 512 and 4096")
    if not 1 <= args.timeout_seconds <= 3600:
        parser.error("--timeout-seconds must be between 1 and 3600")
    if run(args.stock, "--version") != "weaver 0.29.0":
        parser.error("the stock oracle must be Weaver 0.29.0")
    cue_version = run(args.cue, "version").splitlines()[0]
    if cue_version != PINNED_CUE:
        parser.error(f"expected {PINNED_CUE}")
    args.packages = args.packages.resolve(strict=True)
    if run("git", "-C", args.packages, "rev-parse", PINNED_PACKAGES) != PINNED_PACKAGES:
        parser.error("packages checkout does not contain the locked revision")
    if args.semconv_v140 is not None:
        args.semconv_v140 = args.semconv_v140.resolve(strict=True)
        if run("git", "-C", args.semconv_v140, "rev-parse", PINNED_SEMCONV_V140) != PINNED_SEMCONV_V140:
            parser.error("semantic conventions checkout does not contain the locked revision")

    # Projection-only switches are useful during development, but can hide an
    # untested native entry point. Do not inherit them for release evidence.
    env = {key: value for key, value in os.environ.items() if not key.startswith("WEAVER_")}
    env.update(
        CUE=str(args.cue), WEAVER=str(args.stock), WEAVER_CLI=str(args.candidate),
        WEAVER_DIAMOND_NATIVE_TEST="1",
        PATH=f"{args.cue.parent}{os.pathsep}{env.get('PATH', os.defpath)}",
    )
    cases = sorted((ROOT / "cue-native").glob("test*.sh"))
    if not cases:
        parser.error("no tests were found")
    for path in cases:
        if not path.is_file() or not os.access(path, os.X_OK):
            parser.error(f"scenario is not executable: {path.name}")
    names = {path.name for path in cases}
    if missing := set(args.exclusive_scenario) - names:
        parser.error(f"unknown exclusive scenarios: {', '.join(sorted(missing))}")
    exclusive = (MEMORY_HEAVY | set(args.exclusive_scenario)) & names
    evidence = args.evidence.resolve()
    if evidence.is_relative_to(ROOT):
        parser.error("evidence must be outside the source checkout")
    initial_source = source_state()
    revision, dirty, source_digest = initial_source
    manifest = {
        "source": revision,
        "dirty": dirty,
        "sourceStateSha256": source_digest,
        "stockSha256": sha(args.stock),
        "candidateSha256": sha(args.candidate),
        "cueSha256": sha(args.cue),
        "cueVersion": cue_version,
        "packages": PINNED_PACKAGES,
        "nativeDiamond": True,
        "exclusiveScenarios": sorted(exclusive),
        "scenarioTimeoutSeconds": args.timeout_seconds,
    }
    if args.exclusive_cue_memory_mib is not None:
        manifest["exclusiveCueMemoryMiB"] = args.exclusive_cue_memory_mib
    if evidence.exists():
        parser.error("evidence directory already exists")
    hashes = {path.name: sha(path) for path in cases}
    evidence.mkdir()

    def invoke(path):
        log = evidence / f"{path.name}.log"
        # Fixture checkouts are bound after invoke is defined. Derive the
        # per-case environment at launch, not from an early snapshot.
        case_env = env
        if args.exclusive_cue_memory_mib is not None and path.name in exclusive:
            case_env = dict(env, GOMEMLIMIT=f"{args.exclusive_cue_memory_mib}MiB")
        timed_out = False
        with log.open("wb") as stream:
            proc = subprocess.Popen(
                [str(path)], cwd=ROOT, env=case_env, stdout=stream,
                stderr=subprocess.STDOUT, start_new_session=True,
            )
            try:
                status = proc.wait(timeout=args.timeout_seconds)
            except subprocess.TimeoutExpired:
                timed_out = True
                # A test shell may be waiting on CUE, a server, or another child.
                # Terminate the whole isolated group before trusting the log.
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                proc.wait()
                status = 124
        return {
            "scenario": path.name, "scriptSha256": hashes[path.name],
            "status": status, "timedOut": timed_out, "logSha256": sha(log),
        }

    # Some scenarios consume files from the package checkout directly, while
    # others use git archive/show. Resolve both against the same clean pinned
    # tree, not the caller's (possibly modified) working directory.
    with TemporaryDirectory(prefix="weaver-package-oracle-") as directory, (
        evidence / "progress.jsonl"
    ).open("x", encoding="utf-8") as progress:
        snapshot = Path(directory) / "packages"
        manifest["packagesTree"] = pinned_checkout(args.packages, snapshot, PINNED_PACKAGES)
        env["WEAVER_PACKAGES"] = str(snapshot)
        semconv = None
        if args.semconv_v140 is not None:
            semconv = Path(directory) / "semconv-v1.40"
            manifest["semconvV140"] = {
                "revision": PINNED_SEMCONV_V140,
                "tree": pinned_checkout(args.semconv_v140, semconv, PINNED_SEMCONV_V140),
            }
            env["WEAVER_SEMCONV_V140"] = str(semconv)
        write_progress(progress, {
            "kind": "scope", "schema": "weaver-shell-progress/1",
            "verified": False, "expectedScenarioCount": len(cases),
            "jobs": args.jobs, **manifest,
        })
        rows = collect_scenarios(cases, exclusive, args.jobs, invoke,
                                 lambda item: write_progress(progress, item))
        package_drift = oracle_drift(snapshot, PINNED_PACKAGES)
        semconv_drift = semconv is not None and oracle_drift(semconv, PINNED_SEMCONV_V140)
    drift = []
    try:
        if source_state() != initial_source:
            drift.append("source revision, status, or contents")
    except (OSError, subprocess.CalledProcessError, ValueError):
        drift.append("source state could not be read")
    if package_drift:
        drift.append("packages snapshot")
    if semconv_drift:
        drift.append("semantic conventions snapshot")
    for key, path in (("stockSha256", args.stock), ("candidateSha256", args.candidate), ("cueSha256", args.cue)):
        if not path.is_file() or sha(path) != manifest[key]:
            drift.append(key)
    final_cases = {path.name: sha(path) for path in (ROOT / "cue-native").glob("test*.sh") if path.is_file()}
    if final_cases != hashes:
        drift.append("scenario list or contents")
    manifest["inputDrift"] = drift
    manifest["cases"] = rows
    manifest["verifiedScenarioCount"] = 0 if drift else sum(row["status"] == 0 for row in rows)
    result_path = evidence / "result.json"
    result_path.write_text(json.dumps(manifest, indent=2) + "\n")
    # Open only after the final source/oracle drift check and complete receipt.
    # The authoritative result is still result.json, not any progress line.
    with (evidence / "progress.jsonl").open("a", encoding="utf-8") as progress:
        write_progress(progress, {"kind": "complete", "resultSha256": sha(result_path),
                                  "verifiedScenarioCount": manifest["verifiedScenarioCount"]})
    failed = [row for row in rows if row["status"] != 0]
    print(f"Shell scenarios: {len(rows) - len(failed)} of {len(cases)} passed.")
    for row in failed:
        name = row["scenario"]
        reason = f"; exceeded {args.timeout_seconds}s" if row["timedOut"] else ""
        print(f"Failed: {name} (see {name}.log{reason})", file=sys.stderr)
    if drift:
        print(f"Evidence invalidated by input drift: {', '.join(drift)}", file=sys.stderr)
        return 2
    return int(bool(failed))


if __name__ == "__main__":
    sys.exit(main())
