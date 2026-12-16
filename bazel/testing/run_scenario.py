#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Run an offline scenario with exactly its declared fixtures and tools."""

import base64
from hashlib import file_digest
import os
from pathlib import Path, PurePosixPath
import shutil
import signal
import subprocess
import sys
import tarfile
import tempfile

from python.runfiles import runfiles


def required_file(resolver, key):
    path = resolver.Rlocation(key)
    if path is None or not Path(path).is_file():
        raise SystemExit(f"Missing test runfile: {key}")
    return Path(path).absolute()


# Existing SHA-256-pinned source archives and original Git commit/tree identities.
_GIT_FIXTURES = {
    "semconv_v140": (
        "WEAVER_SEMCONV_V140",
        "7fe537301d17919af7d7eb65b32e9be35da2c497",
        "05a67b5cf42f44deeea293450ec12c0edc0d5706",
        "1e39bc2193457f918467ec02c2331a074607112ad8bda7b65304107a978f8478",
    ),
    "packages": (
        "WEAVER_PACKAGES",
        "40f160908195fe8042daeaddfdc6e7e2036aa986",
        "d8f98605f457926f3b1e39d4a269237a0b49ee8a",
        "7aa164e63a8386ce6b3d8a2a0b27f8cdf55a44f1913eb7604c82b0fec1b08344",
    ),
}


def materialize_git_fixture(kind, archive_path, commit_path, private, env):
    variable, commit, tree, digest = _GIT_FIXTURES[kind]
    repo = private / ("git-fixture-" + kind)
    repo.mkdir()
    git_path = shutil.which("git", path=env["PATH"])
    if git_path is None:
        raise SystemExit("Git-dependent scenarios require host Git")
    git = [git_path, "-C", repo]
    env.update({
        "GIT_ALLOW_PROTOCOL": "file",
        "GIT_CONFIG_GLOBAL": str(private / "absent.gitconfig"),
        "GIT_CONFIG_NOSYSTEM": "1",
    })
    with archive_path.open("rb") as src:
        if file_digest(src, "sha256").hexdigest() != digest:
            raise SystemExit(f"Git fixture source archive SHA-256 mismatch: {kind}")
        src.seek(0)
        subprocess.run([*git, "init", "-q", "--object-format=sha1", "--template="],
                       env=env, check=True)

        # Use Git's object and index APIs, not git add: no checkout filters apply.
        # No archive entries are extracted onto the filesystem.
        index = repo / ".git" / "reconstruction-index"
        index_env = {**env, "GIT_INDEX_FILE": str(index)}
        entries = {}
        prefix = None
        with tarfile.open(fileobj=src, mode="r:gz") as archive:
            for item in archive:
                parts = item.name.rstrip("/").split("/")
                path = PurePosixPath(item.name)
                if path.is_absolute() or any(part in ("", ".", "..", ".git") for part in parts):
                    raise SystemExit(f"Invalid Git archive member: {item.name}")
                if prefix is None:
                    prefix = parts[0]
                if parts[0] != prefix:
                    raise SystemExit("Expected one Git archive root")
                if item.isdir():
                    continue
                if not item.isfile() or len(parts) < 2:
                    raise SystemExit(f"Unsupported Git archive member: {item.name}")
                name = "/".join(parts[1:])
                if name in entries:
                    raise SystemExit(f"Duplicate Git archive member: {item.name}")
                with archive.extractfile(item) as contents:
                    oid = subprocess.check_output([*git, "hash-object", "-w", "--stdin"],
                                                  env=env, input=contents.read()).strip()
                mode = b"100755" if item.mode & 0o100 else b"100644"
                entries[name] = mode + b" " + oid + b"\t" + os.fsencode(name) + b"\0"
        subprocess.run([*git, "update-index", "-z", "--index-info"], env=index_env,
                       input=b"".join(entries.values()), check=True)
        actual = subprocess.check_output([*git, "write-tree"], env=index_env, text=True).strip()
        index.unlink()
        if actual != tree:
            raise SystemExit(f"Git fixture tree mismatch: {kind}")

    original = base64.b64decode(b"".join(commit_path.read_bytes().split()), validate=True)
    if not original.startswith(f"tree {tree}\n".encode("ascii")):
        raise SystemExit(f"Git fixture commit tree mismatch: {kind}")
    got = subprocess.check_output([*git, "hash-object", "-w", "-t", "commit", "--stdin"],
                                  env=env, input=original).decode("ascii").strip()
    if got != commit:
        raise SystemExit(f"Git fixture commit identity mismatch: {kind}")
    (repo / ".git" / "shallow").write_text(commit + "\n", encoding="ascii")
    subprocess.run([*git, "fsck", "--strict", "--no-reflogs", commit], env=env, check=True)
    subprocess.run([*git, "checkout", "--detach", "--quiet", commit], env=env, check=True)
    if (subprocess.check_output([*git, "rev-parse", "HEAD"], env=env, text=True).strip() != commit
            or subprocess.check_output([*git, "rev-parse", "HEAD^{tree}"], env=env, text=True).strip() != tree
            or subprocess.check_output([*git, "rev-parse", "--is-shallow-repository"], env=env, text=True).strip() != "true"
            or subprocess.check_output([*git, "status", "--porcelain=v1", "--untracked-files=all"], env=env)
            or subprocess.check_output([*git, "remote"], env=env)
            or (repo / ".git" / "objects" / "info" / "alternates").exists()):
        raise SystemExit(f"Git fixture is not an isolated checkout: {kind}")
    env[variable] = str(repo)


# No caller-chosen environment variables: each sealed script gets the precise
# profile binding(s) its existing assertions consume, or fails before running.
_PROFILE_CASES = {
    "test-local-attribute-tree.sh": ("all-off", "WEAVER_ENGINE_FREE_CLI", b"Pinned stock attribute namespace output is byte-exact"),
    "test-local-flat-files.sh": ("all-off", "WEAVER_ENGINE_FREE_CLI", b"requested host profile controls passed."),
    "test-local-metric-tree.sh": ("all-off", "WEAVER_ENGINE_FREE_CLI", b"Authored CUE metric namespace files match pinned stock"),
    "test-local-schema-url-generator.sh": ("all-off", "WEAVER_ENGINE_FREE_CLI", b"qualified requested native CLI profiles."),
    "test-policy-package-effects.sh": ("no-rego", "WEAVER_NO_REGO_CLI", b"Pinned default and explicit policy selection"),
    "test-schema-publication-denial.sh": ("all-off", "WEAVER_ENGINE_FREE", None),
    "test-stats-authored-manifest-name.sh": ("all-off", "WEAVER_ENGINE_FREE_CLI", b"Stats retains the stock fixture's authored label"),
    "test-v2-attribute-experimental-alias.sh": ("no-rego", "WEAVER_NO_REGO_CLI", b"Raw V2 attribute experimental aliases development"),
    "test-v2-privacy-sensitivity.sh": ("all-off", "WEAVER_ENGINE_FREE_CLI", b"V2 privacy strings preserve definition inheritance"),
}


def _profile_digest(executable):
    with executable.open("rb") as stream:
        if stream.read(4) != b"\x7fELF":
            raise SystemExit(f"Expected a configured Weaver ELF: {executable.name}")
        stream.seek(0)
        return file_digest(stream, "sha256").hexdigest()




def main():
    resolver = runfiles.Create()
    if resolver is None:
        raise SystemExit("This scenario must be launched by Bazel")
    script, cue_key, candidate_key, stock_key, archive_key, git_kind, git_archive_key, git_commit_key, resource_profile, downstream_archive, downstream_commit, *args = sys.argv[1:]
    loopback = args.pop(0).split("=", 1)[1] if args and args[0].startswith("--isolated-loopback=") else ""
    if resource_profile not in {"standard", "exclusive"}:
        raise SystemExit(f"Unknown scenario resource profile: {resource_profile}")
    exclusive = resource_profile == "exclusive"
    cue = required_file(resolver, cue_key)
    candidate = required_file(resolver, candidate_key) if candidate_key != "-" else None
    stock = required_file(resolver, stock_key) if stock_key != "-" else None
    workspace = script.split("/", 1)[0]
    scenario_path = script.split("/", 1)[1]
    profile = _PROFILE_CASES.get(Path(scenario_path).name) if scenario_path.startswith("cue-native/") else None
    alternate = None
    if args and args[0].startswith("--alternate-profile="):
        if len(args) < 2 or profile is None or args[0] != "--alternate-profile=" + profile[0] or candidate is None:
            raise SystemExit("Invalid alternate-profile inputs for scenario")
        alternate = required_file(resolver, args[1])
        args = args[2:]
        candidate_hash = _profile_digest(candidate)
        alternate_hash = _profile_digest(alternate)
        if alternate_hash == candidate_hash:
            raise SystemExit("Alternate Weaver executable equals the default executable")
    elif profile is not None:
        raise SystemExit("Expected an alternate profile; refusing to skip the original assertions")

    fixtures = [key for arg in args for key in arg.split()]
    with tempfile.TemporaryDirectory(dir=os.environ["TEST_TMPDIR"]) as directory:
        private = Path(directory)
        tree = private / "workspace"
        for key in [script, *fixtures]:
            repo, name = key.split("/", 1)
            path = Path(name)
            if repo != workspace or path.is_absolute() or ".." in path.parts:
                raise SystemExit(f"Non-local test fixture: {key}")
            target = tree / path
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(required_file(resolver, key), target)

        tools = private / "bin"
        tools.mkdir()
        (tools / "cue").symlink_to(cue)
        (tools / "python3").symlink_to(Path(sys.executable).absolute())
        env = {
            "PATH": f"{tools}:/usr/bin:/bin",
            "HOME": str(private),
            "TMPDIR": str(private),
            "XDG_CACHE_HOME": str(private / "cache"),
            "XDG_CONFIG_HOME": str(private / "config"),
            "LC_ALL": "C",
            "TZ": "UTC",
            "NO_COLOR": "1",
            "CUE_REGISTRY": "none",
            "CUE": str(cue),
            "WEAVER_DIAMOND_NATIVE_TEST": "1",
            "GOMAXPROCS": "2",
            "GOMEMLIMIT": "3000MiB" if exclusive else "1500MiB",
            "RAYON_NUM_THREADS": "2",
        }
        if subprocess.check_output([cue, "version"], env=env, text=True).splitlines()[0] != "cue version v0.18.0":
            raise SystemExit("Expected pinned CUE v0.18.0")
        if stock is not None:
            if subprocess.check_output([stock, "--version"], env=env, text=True).strip() != "weaver 0.29.0":
                raise SystemExit("Expected pinned stock Weaver v0.29.0")
            env["WEAVER"] = str(stock)
        if candidate is not None:
            env["WEAVER_CLI"] = str(candidate)
            if script == f"{workspace}/cue-native/test-stock-public-group-reexport.sh":
                env["WEAVER_REEXPORT_CLI"] = str(candidate)
        if archive_key != "-":
            env["WEAVER_PACKAGES_ARCHIVE"] = str(required_file(resolver, archive_key))
        if git_kind != "-":
            materialize_git_fixture(git_kind, required_file(resolver, git_archive_key),
                                    required_file(resolver, git_commit_key), private, env)
        if downstream_archive != "-" or downstream_commit != "-":
            if (downstream_archive == "-" or downstream_commit == "-" or git_kind != "packages"
                    or script != f"{workspace}/cue-native/test-qualification-runner.sh"):
                raise SystemExit("Unexpected qualification runner downstream fixture")
            materialize_git_fixture("semconv_v140", required_file(resolver, downstream_archive),
                                    required_file(resolver, downstream_commit), private, env)
        if "TEST_UNDECLARED_OUTPUTS_DIR" in os.environ:
            env["SCENARIO_OUTPUT_DIR"] = os.environ["TEST_UNDECLARED_OUTPUTS_DIR"]
        if scenario_path == "cue-native/test-code-location-evolution.sh":
            if candidate is None or git_kind != "semconv_v140":
                raise SystemExit("code-location evolution requires the candidate CLI and pinned SemConv snapshot")
            env["WEAVER_CODE_LOCATION_EVOLUTION_CLI"] = "1"
        if loopback:
            from runpy import run_path
            admission = run_path(str(Path(__file__).with_name("loopback_admission.py")))
            admission["require_isolated_loopback"](loopback, env)
        command = ["/bin/sh", tree / scenario_path]
        if alternate is not None:
            env[profile[1]] = str(alternate)
            if scenario_path == "cue-native/test-policy-package-effects.sh":
                env["WEAVER_EXPLICIT_PACKAGE_CLI"] = str(candidate)
            if subprocess.check_output([alternate, "--version"], env=env, text=True).strip() != "weaver 0.29.0":
                raise SystemExit("Alternate executable version does not match pinned Weaver")
            result = subprocess.run(command, cwd=tree, env=env, stdout=subprocess.PIPE)
            sys.stdout.buffer.write(result.stdout)
            if result.returncode:
                return result.returncode
            if profile[2] and profile[2] not in result.stdout:
                raise SystemExit("Missing original scenario completion marker")
            if scenario_path == "cue-native/test-policy-package-effects.sh":
                import json
                effects = [json.loads(line) for line in result.stdout.splitlines() if line.startswith(b'{"after"')]
                observed = {(row.get("output_effect_case"), row.get("started_with_resolved")) for row in effects}
                required = {(f"explicit-native-{i}", existing) for i in range(2) for existing in (False, True)}
                if not required.issubset(observed):
                    raise SystemExit("Missing explicit/default or no-Rego package effect branch")
            print(f"Qualified {profile[0]} ELF {alternate_hash} alongside default {candidate_hash}")
            return 0
        if not exclusive:
            return subprocess.call(command, cwd=tree, env=env)
        # Match the sealed release roster's 600s outer watchdog. The
        # historical scripts keep their own internal deadlines unchanged.
        with subprocess.Popen(command, cwd=tree, env=env, start_new_session=True) as child:
            try:
                return child.wait(timeout=600)
            except subprocess.TimeoutExpired:
                try:
                    os.killpg(child.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                child.wait()
                print(f"{command[1].name}: exceeded the 600s release scenario deadline", file=sys.stderr)
                return 124


if __name__ == "__main__":
    sys.exit(main())
