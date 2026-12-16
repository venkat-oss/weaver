# SPDX-License-Identifier: Apache-2.0
"""Smoke-test exactly the distribution built by Bazel."""
import hashlib
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import sys
import tarfile
from tempfile import TemporaryDirectory


def sha(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def smoke(archive_path, checksum, fixture, *, static_inputs=(), run_static=False):
    if run_static and not static_inputs:
        raise ValueError("static runtime check requires static provenance inputs")
    fixture_data = runpy.run_path(str(fixture))
    require = fixture_data["require"]
    require(checksum.read_text() == f"{sha(archive_path)}  {archive_path.name}\n", "wrong checksum")
    executables = ("weaver", "libexec/weaver", "libexec/cue")
    ordinary = ("receipt.json", "licenses/cue.txt", "licenses/weaver.txt")
    with TemporaryDirectory(dir=os.environ.get("TEST_TMPDIR")) as work:
        root = Path(work)
        pair = root / "relocated pair"
        with tarfile.open(archive_path) as archive:
            names = [member.name for member in archive.getmembers()]
            expected = {"weaver-cue/" + name for name in (*executables, *ordinary, "libexec", "licenses")}
            require(len(names) == len(expected) and set(names) == expected, "unexpected archive layout")
            require(all(member.uid == member.gid == member.mtime == 0 for member in archive),
                    "non-deterministic metadata")
            for name in (*executables, *ordinary):
                member = archive.getmember("weaver-cue/" + name)
                mode = 0o755 if name in executables else 0o644
                require(member.isfile() and member.mode == mode and member.size > 0, f"bad archived {name}")
                path = pair / name
                path.parent.mkdir(parents=True, exist_ok=True)
                with archive.extractfile(member) as source, path.open("xb") as dest:
                    shutil.copyfileobj(source, dest)
                path.chmod(mode)
        launcher = pair / "weaver"
        cue = pair / "libexec/cue"
        receipt = json.loads((pair / "receipt.json").read_text())
        require(receipt["target"] == "linux/amd64" and receipt["cueVersion"] == "v0.18.0"
                and receipt["weaverSha256"] == sha(pair / "libexec/weaver")
                and receipt["cueSha256"] == sha(cue) and receipt["launcherSha256"] == sha(launcher),
                "incorrect pair receipt")
        if static_inputs:
            installer_file, expected_binary, cue_archive, weaver_license = static_inputs
            installer = runpy.run_path(str(installer_file))
            for executable in (pair / "libexec/weaver", cue):
                installer["verify_elf"](executable, 62, static=True)
            require(receipt["format"] == "weaver-static-linux-pair/v1"
                    and receipt["weaverElf"] == receipt["cueElf"] == "static-no-interp-or-needed"
                    and receipt["weaverSha256"] == sha(expected_binary)
                    and receipt["cueArchiveSha256"] == sha(cue_archive), "invalid static provenance")
            require((pair / "licenses/weaver.txt").read_bytes() == weaver_license.read_bytes(),
                    "wrong Weaver license")
            with tarfile.open(cue_archive, "r:gz") as upstream:
                member = upstream.getmember("LICENSE")
                with upstream.extractfile(member) as source:
                    require((pair / "licenses/cue.txt").read_bytes() == source.read(), "wrong CUE license")
            require(receipt["licenseSha256"] == {
                name: sha(pair / f"licenses/{name}.txt") for name in ("cue", "weaver")
            }, "wrong receipt license hashes")
            if not run_static:
                return
        else:
            require(receipt["format"] == "weaver-linux-pair/v1", "wrong GNU pair receipt format")
        env = {
            "HOME": work, "XDG_CONFIG_HOME": work, "TMPDIR": work, "NO_COLOR": "1",
            "GOMAXPROCS": "2", "PATH": str(root / "empty-path"), "CUE_REGISTRY": "none",
        }

        def run(*args, status=0):
            result = subprocess.run(args, cwd=root, env=env, timeout=90, capture_output=True)
            require(result.returncode == status, f"{args[0]}: wrong exit status: {result.stderr!r}")
            return result

        require(run(launcher, "--version").stdout.startswith(b"weaver "), "wrong Weaver version")
        require(run(cue, "version").stdout.splitlines()[0] == b"cue version v0.18.0", "wrong CUE version")
        model, cfg = root / "registry.cue", root / "weaver.toml"
        model.write_text(fixture_data["REGISTRY"])
        cfg.touch()
        command = (
            launcher, "--quiet", "--config", cfg, "registry", "package", "--v2", "--skip-policies",
            "--cue-file", model, "--diagnostic-format", "json", "--resolved-registry-uri", "resolved.yaml", "-o",
        )
        destination = root / "registry-package"
        run(*command, destination)
        require({item.name for item in destination.iterdir()} == {"manifest.yaml", "resolved.yaml"},
                "unexpected output")
        fixture_data["package_values"](json.loads(run(cue, "export", destination / "resolved.yaml").stdout))
        cue.unlink()
        refused = root / "must-stay-absent"
        failure = run(*command, refused, status=126)
        require(not refused.exists() and not failure.stdout and b"pair is incomplete" in failure.stderr,
                "launcher did not reject the missing sidecar")


if __name__ == "__main__":
    from python.runfiles import runfiles

    r = runfiles.Create()
    args = sys.argv[1:]
    run_static = args[:1] == ["--static-runtime"]
    if run_static:
        args = args[1:]
    inputs = [Path(r.Rlocation(arg)) for arg in args]
    smoke(*inputs[:3], static_inputs=inputs[3:], run_static=run_static)
