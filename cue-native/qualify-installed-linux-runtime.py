#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Exercise the installed launcher on an isolated native Linux host."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
from pathlib import Path
import platform
import shutil
import struct
import subprocess
import sys
from tempfile import TemporaryDirectory

INSTALL = Path(__file__).with_name("install-linux-runtime.py").resolve()
REGISTRY = """package registry
publication: {
    schema_url: "https://example.test/installed/1.0.0"
    description: "Installed pair."
    stability: "stable"
}
registry: {
    attributes: "installed.retries": {
        type: "int"
        stability: "stable"
        brief: "Retry count."
        examples: [9007199254740993]
    }
    metrics: "installed.mode": {
        brief: "Installed mode."
        stability: "stable"
        requirement_level: "opt_in"
        instrument: "gauge"
        unit: "1"
        attributes: "installed.retries": requirement_level: "required"
    }
}
"""


def sha(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def require(condition, detail):
    if not condition:
        raise ValueError(detail)


def package_values(resolved):
    metric, = resolved["registry"]["metrics"]
    binding, = metric["attributes"]
    attribute = resolved["attribute_catalog"][binding["base"]]
    require(resolved["schema_url"] == "https://example.test/installed/1.0.0"
            and metric["name"] == "installed.mode" and binding["requirement_level"] == "required"
            and attribute["key"] == "installed.retries" and attribute["examples"] == [9007199254740993],
            "launcher lost registry identity, the binding, or the exact integer token")


def namespace_smoke(root, pair, remove_runtime=False):
    """Run a GNU x86_64 installed pair in an unprivileged namespace fixture."""
    require(platform.system() == "Linux" and platform.machine() == "x86_64",
            "namespace smoke requires a GNU x86_64 Linux fixture host")
    rootfs = root / "namespace-root"
    rootfs.mkdir(exist_ok=True)
    for path in ("/bin/sh", "/lib64/ld-linux-x86-64.so.2",
                 "/lib/x86_64-linux-gnu/libc.so.6", "/lib/x86_64-linux-gnu/libm.so.6",
                 "/lib/x86_64-linux-gnu/libgcc_s.so.1"):
        src = Path(path)
        dest = rootfs / src.relative_to("/")
        dest.parent.mkdir(exist_ok=True, parents=True)
        if not dest.exists():
            shutil.copyfile(src, dest)
            dest.chmod(0o755)
    for path in ("dev", "etc", "opt/weaver", "tmp"):
        (rootfs / path).mkdir(exist_ok=True, parents=True)
    (rootfs / "dev/null").touch()
    config = rootfs / "etc/weaver.toml"
    config.touch()
    (rootfs / "etc/model.cue").write_text(REGISTRY)
    unshare = shutil.which("unshare")
    bwrap = shutil.which("bwrap")
    readlink = shutil.which("readlink")
    require(unshare and bwrap and readlink,
            "namespace smoke requires unshare, bwrap and readlink on PATH")
    netns = str(Path("/proc/self/ns/net").readlink())
    # Keep the host shell available only before bwrap. Check the network
    # namespace identity before launching the reduced fixture.
    enter = 'test "$("$1" /proc/self/ns/net)" != "$2" || exit 87; shift 2; exec "$@"'
    wrapper = [
        unshare, "--user", "--map-root-user", "--net", "/bin/sh", "-c", enter, "sh",
        readlink, netns, bwrap, "--unshare-user", "--unshare-pid", "--unshare-ipc",
        "--unshare-uts", "--die-with-parent", "--uid", "65532", "--gid", "65532",
        "--clearenv", "--setenv", "PATH", "/bin", "--setenv", "HOME", "/tmp",
        "--setenv", "XDG_CONFIG_HOME", "/tmp", "--setenv", "CUE_REGISTRY", "none",
        "--setenv", "GOMAXPROCS", "2", "--ro-bind", rootfs, "/",
        "--ro-bind", pair, "/opt/weaver", "--dev-bind", "/dev/null", "/dev/null",
        "--tmpfs", "/tmp", "--chdir", "/tmp",
    ]
    package = [
        "/opt/weaver/weaver", "--quiet", "--config", "/etc/weaver.toml", "registry", "package",
        "--v2", "--skip-policies", "--cue-file", "/etc/model.cue", "--diagnostic-format", "json",
        "--resolved-registry-uri", "resolved.yaml", "-o",
    ]
    if remove_runtime:
        script = """set -eu
mkdir_check=/tmp/not-created
"$@" "$mkdir_check" && exit 89
rc=$?
test ! -e "$mkdir_check"
exit "$rc"
"""
    else:
        script = """set -eu
test ! -w /opt/weaver
test ! -w /etc/model.cue
"$@" /tmp/package
test -f /tmp/package/manifest.yaml
exec /opt/weaver/libexec/cue export /tmp/package/resolved.yaml
"""
    result = subprocess.run([*wrapper, "/bin/sh", "-c", script, "sh", *package],
                            capture_output=True, timeout=90)
    if remove_runtime:
        require(result.returncode == 126 and not result.stdout and b"pair is incomplete" in result.stderr,
                f"namespace missing runtime must refuse without output: {result.stderr[-1000:]!r}")
    else:
        require(result.returncode == 0, f"namespace package failed: {result.stderr[-1000:]!r}")
        package_values(json.loads(result.stdout))


def qualify(candidate, candidate_sha, archive, root, *, namespace=False):
    native = {"x86_64": "amd64", "aarch64": "arm64"}[platform.machine()]
    wrong = "arm64" if native == "amd64" else "amd64"
    fallback = root / "fallback"
    fallback.mkdir()
    fake_cue = fallback / "cue"
    fake_cue.write_text("#!/bin/sh\nprintf 'fallback CUE must never run\\n' >&2\nexit 77\n")
    fake_cue.chmod(0o755)
    home = root / "home"
    home.mkdir()
    source = root / "registry.cue"
    source.write_text(REGISTRY)
    config = root / "weaver.toml"
    config.touch()
    env = {
        "HOME": str(home), "XDG_CONFIG_HOME": str(home), "TMPDIR": str(home),
        "NO_COLOR": "1", "GOMAXPROCS": "2", "PATH": str(fallback),
    }

    def run(argv, exit_code, diagnostic=None, path=None):
        proc = subprocess.run(list(map(str, argv)), cwd=root,
                              env=env if path is None else {**env, "PATH": path},
                              capture_output=True, timeout=90)
        require(proc.returncode == exit_code and (diagnostic is None or diagnostic in proc.stderr),
                f"{argv[0]}: expected exit {exit_code} and {diagnostic!r}; got "
                f"{proc.returncode}: {proc.stderr[-1000:]!r}")
        return proc

    def install(destination, *, digest=candidate_sha, binary=candidate, cue=archive, target=native):
        return [sys.executable, INSTALL, "--target", target, "--weaver", binary,
                "--weaver-sha256", digest, "--cue-archive", cue, destination]

    absent = root / "absent"
    run(install(absent, target=wrong), 1, b"requires a native linux/")
    run(install(absent, digest="0" * 64), 1, b"Weaver SHA-256 mismatch")
    corrupt = root / "corrupt.tar.gz"
    corrupt.write_bytes(b"not a publisher archive")
    run(install(absent, cue=corrupt), 1, b"CUE publisher archive SHA-256 mismatch")
    synthetic = root / "wrong-elf"
    with candidate.open("rb") as inp:
        header = bytearray(inp.read(64))
    struct.pack_into("<H", header, 18, 183 if native == "amd64" else 62)
    synthetic.write_bytes(header)
    run(install(absent, digest=sha(synthetic), binary=synthetic), 1, b"wrong ELF type or machine")
    require(not absent.exists(), "a rejected install published a destination")
    require(not list(root.glob(".weaver-install-*")), "a rejected install leaked its private staging tree")
    occupied = root / "occupied"
    occupied.mkdir()
    occupied_id = occupied.stat().st_ino
    run(install(occupied), 1, b"destination already exists")
    require(occupied.stat().st_ino == occupied_id and not list(occupied.iterdir()),
            "the installer replaced a pre-existing empty directory")
    broken = root / "broken"
    broken.symlink_to(absent)
    run(install(broken), 1, b"destination already exists")
    require(broken.is_symlink() and broken.readlink() == absent, "the installer touched a dangling symlink")

    contender = root / "contended pair"
    argv = list(map(str, install(contender)))
    with ThreadPoolExecutor(max_workers=2) as pool:
        futures = [
            pool.submit(subprocess.run, argv, cwd=root, env=env, capture_output=True, timeout=90)
            for _ in range(2)
        ]
        winner, loser = sorted((future.result() for future in futures), key=lambda p: p.returncode)
    require(winner.returncode == 0 and loser.returncode == 1 and not loser.stdout,
            f"concurrent install did not have exactly one winner: {winner}, {loser}")
    require(sha(contender / "libexec/weaver") == candidate_sha
            and (contender / "receipt.json").is_file()
            and not list(root.glob(".weaver-install-*")),
            "concurrent install did not leave an intact pair")
    shutil.rmtree(contender)

    prefix = root / "installed pair"
    installed = run(install(prefix), 0)
    require(installed.stdout.decode().strip() == str(prefix / "weaver"), "wrong launcher path on install")
    run(install(prefix), 1, b"destination already exists")
    require(sha(prefix / "libexec/weaver") == candidate_sha, "installed candidate bytes changed")
    receipt = json.loads((prefix / "receipt.json").read_text())
    require(receipt == {
        "format": "weaver-linux-pair/v1", "target": f"linux/{native}", "cueVersion": "v0.17.1",
        "cueArchiveSha256": sha(archive), "cueSha256": sha(prefix / "libexec/cue"),
        "weaverSha256": candidate_sha, "launcherSha256": sha(prefix / "weaver"),
    }, "installation receipt does not describe the installed artifacts")
    moved = root / "relocated pair"
    prefix.rename(moved)
    launcher = moved / "weaver"
    version = run(["weaver", "--version"], 0, path=f"{moved}:{fallback}")
    require(version.stdout.startswith(b"weaver "), "installed PATH entry didn't execute Weaver")
    package = ["--quiet", "--config", config, "registry", "package", "--v2", "--skip-policies",
               "--cue-file", source, "--diagnostic-format", "json", "--resolved-registry-uri", "resolved.yaml", "-o"]
    output = root / "package"
    run([launcher, *package, output], 0)
    require({p.name for p in output.iterdir()} == {"manifest.yaml", "resolved.yaml"},
            "launcher emitted unexpected package files")
    cue = moved / "libexec/cue"
    cue_version = run([cue, "version"], 0)
    require(cue_version.stdout.splitlines()[0] == b"cue version v0.17.1", "wrong installed CUE version")
    resolved = json.loads(run([cue, "export", output / "resolved.yaml"], 0).stdout)
    package_values(resolved)
    if namespace:
        namespace_smoke(root, moved)

    (moved / "libexec" / "cue").unlink()
    if namespace:
        namespace_smoke(root, moved, remove_runtime=True)
    before = {p.name: (p.read_bytes(), p.stat().st_ino, p.stat().st_mtime_ns) for p in output.iterdir()}
    run([launcher, *package, absent], 126, b"pair is incomplete")
    run([launcher, *package, output], 126, b"pair is incomplete")
    require(not absent.exists() and before == {
        p.name: (p.read_bytes(), p.stat().st_ino, p.stat().st_mtime_ns) for p in output.iterdir()},
        "an incomplete pair changed outputs")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--candidate", type=Path, required=True)
    parser.add_argument("--candidate-sha256", required=True)
    parser.add_argument("--cue-archive", type=Path, required=True)
    parser.add_argument("--namespace-smoke", action="store_true",
                        help="also package with the installed candidate in a GNU amd64 namespace fixture")
    options = parser.parse_args()
    try:
        with TemporaryDirectory(prefix="weaver-installed-qualification-") as temp:
            qualify(options.candidate.resolve(strict=True), options.candidate_sha256,
                    options.cue_archive.resolve(strict=True), Path(temp), namespace=options.namespace_smoke)
    except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        parser.exit(1, f"Installed Weaver qualification failed: {error}\n")
    if options.namespace_smoke:
        print("Verified native GNU amd64 namespace packaging (not OCI, Alpine, or musl).")
    print("Verified offline install, relocation, installed PATH launch, and refusal without output or fallback.")


if __name__ == "__main__":
    main()
