#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Executable gate for an explicit GNU installed profile; stock baseline runnable now."""
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory

if len(sys.argv) != 3:
    sys.exit("usage: qualify-paired-stats-activation.py COMPILED_PILOT_ELF PINNED_CUE_ARCHIVE")
candidate, archive = (Path(value).resolve(strict=True) for value in sys.argv[1:])
module = Path(__file__).resolve().parent
lock = runpy.run_path(str(module / "locked-stock-graph.py"))
stock = lock["executable"](os.environ.get("WEAVER", "weaver"))
assert lock["file_sha"](stock) == lock["STOCK"]
data = lock["SOURCE"]
authentic = data / "registry-test-v2-dep/group_import_registry/registry"
for filename, digest in (
    ("manifest.yaml", "da66915246dda9f576ef485e420a537daa5bdda99cdc1bbbb1c3be0afd5e0af8"),
    ("registry.yaml", "203535fdd3cf78fcd110bfb5e4edff10c114348aa3f10cceff8d78742728671b"),
):
    assert lock["file_sha"](authentic / filename) == digest

with TemporaryDirectory(prefix="weaver-paired-stats-activation-") as temp:
    work = Path(temp)
    cwd = work / "cwd"
    cwd.mkdir()
    # Stock resolver uses this upstream fixture's relative registry_path.
    (cwd / "data").symlink_to(data, target_is_directory=True)
    home = work / "home"
    home.mkdir()
    config = work / "weaver.toml"
    config.touch()
    poison_dir = work / "poison"
    poison_dir.mkdir()
    marker = work / "ambient-cue-ran"
    dummy = poison_dir / "cue"
    dummy.write_text(f'#!/bin/sh\nprintf hit > "{marker}"\nexit 72\n')
    dummy.chmod(0o755)
    env = {**lock["ENV"], "HOME": str(home), "XDG_CACHE_HOME": str(home / ".cache"),
           "GOMAXPROCS": "2", "GOMEMLIMIT": "400MiB", "CUE_REGISTRY": "none",
           "PATH": f'{poison_dir}:{os.environ["PATH"]}', "WEAVER_CUE": str(dummy),
           "WEAVER_PROFILE": "paired-local-v2-stats"}
    assert subprocess.run(["cue", "version"], cwd=cwd, env=env).returncode == 72
    marker.unlink()

    def make_source(name, format_line=True):
        directory = work / name
        directory.mkdir()
        shutil.copyfile(module / "testdata/events/model.yaml", directory / "model.yaml")
        (directory / "manifest.yaml").write_text(
            ("file_format: definition_manifest/2.0\n" if format_line else "") +
            "schema_url: https://example.test/stats-pilot/1.0.0\nstability: stable\n"
        )
        return directory

    flat = make_source("flat")
    omitted = make_source("omitted", False)
    broken = make_source("broken")
    content = (broken / "model.yaml").read_text()
    assert "ref: app.status" in content
    (broken / "model.yaml").write_text(content.replace("ref: app.status", "ref: app.absent"))

    def stats(binary, src, options=None, settings=config, explicit=False, global_flags=("--quiet",)):
        options = ("--format", "json") if options is None else options
        return subprocess.run(
            [binary, *global_flags, "--config", settings, "registry", "stats", "--v2",
             "--diagnostic-format", "json", "-r", src, *options,
             *(("--cue-local-directory",) if explicit else ())],
            cwd=cwd, env=env, capture_output=True, timeout=20,
        )

    def decoded(stdout):
        model = json.loads(stdout)
        model["registry"]["events"]["event_names"].sort()
        return model

    def same_json(left, right):
        assert left.returncode == right.returncode == 0, (left, right)
        assert decoded(left.stdout) == decoded(right.stdout)
        assert json.loads(left.stderr or "[]") == json.loads(right.stderr or "[]")

    def refusal(output, key):
        assert output.returncode != 0 and not output.stdout and key in output.stderr.lower(), output

    stock_variants = [stats(stock, entry) for entry in (flat, omitted)]
    for expected in stock_variants:
        assert not expected.stderr and decoded(expected.stdout)["registry"]["events"]["common"]["count"] == 2
    stock_dependency = stats(stock, authentic)
    assert stock_dependency.returncode == 0
    assert decoded(stock_dependency.stdout)["registry"]["attribute_groups"]["common"]["count"] == 1
    stock_text = stats(stock, flat, ())
    assert stock_text.returncode == 0 and b"Stats:" in stock_text.stdout
    assert not marker.exists()

    def progress(stderr):
        # The stock CLI prints wall time to stderr when it logs progress.
        return [
            line for line in stderr.splitlines()
            if not line.startswith(b"Total execution time: ")
        ]

    compatibility_modes = ((), ("--debug",), ("--quiet", "--debug"))
    stock_compatibility = {
        flags: stats(stock, authentic, global_flags=flags) for flags in compatibility_modes
    }
    for flags, expected in stock_compatibility.items():
        assert expected.returncode == 0
        if "--quiet" in flags:
            assert not expected.stderr
        else:
            assert b"Weaver Registry Stats" in progress(expected.stderr)
            assert any(line.startswith(b"Computing stats for registry") for line in progress(expected.stderr))
            assert any(b"Found registry manifest:" in line for line in progress(expected.stderr))
            assert (b"Debug is set to 1" in progress(expected.stderr)) == ("--debug" in flags)

    def check_compatibility_modes(launcher):
        # This local registry has a dependency; success proves that none of
        # these modes was dispatched to the limited CUE stats resolver.
        for flags, expected in stock_compatibility.items():
            result = stats(launcher, authentic, global_flags=flags)
            assert result.returncode == expected.returncode == 0, (flags, result)
            assert decoded(result.stdout) == decoded(expected.stdout), flags
            assert progress(result.stderr) == progress(expected.stderr), (flags, result, expected)
        assert not marker.exists()

    def check_overrides(binary, key):
        folders = (cwd / "stats_templates", work / f"{key}-template")
        for directory in folders:
            layout = directory / "json"
            layout.mkdir(parents=True)
            (layout / "weaver.yaml").write_text(
                "templates:\n  - template: marker.txt.j2\n    filter: .\n    application_mode: single\n"
            )
            (layout / "marker.txt.j2").write_text("override/{{ctx.version}}")
        override = stats(binary, flat)
        assert override.returncode == 0 and override.stdout.strip() == b"override/v2", override
        shutil.rmtree(folders[0])
        folders[0].mkdir()
        (folders[0] / "json").write_text("matching plain file, not builtin JSON")
        override = stats(binary, flat)
        assert override.returncode == 0 and not override.stdout and not override.stderr, override
        shutil.rmtree(folders[0])
        override = stats(binary, flat, ("--format", "json", "--templates", folders[1]))
        assert override.returncode == 0 and override.stdout.strip() == b"override/v2", override
        configured = work / f"{key}-override.toml"
        configured.write_text(f"[stats]\ntemplates = {json.dumps(str(folders[1]))}\n")
        override = stats(binary, flat, settings=configured)
        assert override.returncode == 0 and override.stdout.strip() == b"override/v2", override
        output = work / f"{key}-out"
        alternate = stats(binary, flat, ("--format", "json", "--output", output))
        assert alternate.returncode == 0 and not alternate.stdout, alternate
        assert decoded((output / "stats.json").read_bytes()) == decoded(stock_variants[0].stdout)

    check_overrides(stock, "stock")

    def install(binary, destination, profile=True):
        return subprocess.run(
            [sys.executable, module / "install-linux-runtime.py", "--target", "amd64",
             "--weaver", binary, "--weaver-sha256", lock["file_sha"](binary),
             "--cue-archive", archive, *(("--profile", "paired-local-v2-stats") if profile else ()),
             destination], cwd=cwd, env=env, capture_output=True, timeout=25,
        )

    ordinary = work / "same binary, ordinary installation"
    standard = install(candidate, ordinary, profile=False)
    assert standard.returncode == 0, standard
    assert "installationProfile" not in json.loads((ordinary / "receipt.json").read_text())
    # Same feature-enabled ELF with ordinary installer name remains legacy,
    # even under forged environment and a real pinned sidecar.
    ordinary_stats = stats(ordinary / "weaver", authentic)
    same_json(ordinary_stats, stock_dependency)
    wrong = work / "wrong binary"
    rejected = install(stock, wrong)
    assert rejected.returncode != 0 and b"does not support" in rejected.stderr and not wrong.exists(), rejected

    original = work / "initial profile"
    installed = install(candidate, original)
    assert installed.returncode == 0, installed
    pair = work / "relocated profile"
    original.rename(pair)
    receipt_path = pair / "receipt.json"
    receipt = json.loads(receipt_path.read_text())
    assert receipt["installationProfile"] == "paired-local-v2-stats/v1"
    launcher = pair / "weaver"
    sidecar = pair / "libexec/cue"
    assert receipt["launcherSha256"] == lock["file_sha"](launcher)
    assert receipt["weaverSha256"] == lock["file_sha"](pair / "libexec/weaver-paired-local-v2-stats")
    actual_pin = "b1e73b13d87ed1812de7626108324600f478b9b862bc926f9a360ffd01d19297"
    assert receipt["cueSha256"] == lock["file_sha"](sidecar) == actual_pin
    for source, reference in zip((flat, omitted), stock_variants, strict=True):
        same_json(stats(launcher, source), reference)
    refusal(stats(launcher, broken), b"app.absent")
    refusal(stats(launcher, authentic), b"dependenc")
    check_compatibility_modes(launcher)

    # No private path injection for the existing explicit modes: these
    # are intentionally ambient under the opt-in pilot launcher. The
    # standard pair still prepends its sidecar for its explicit modes.
    ambient = stats(launcher, omitted, explicit=True)
    refusal(ambient, b"could not decode directory yaml")
    assert marker.read_text() == "hit"
    marker.unlink()
    ambient_file = subprocess.run(
        [launcher, "--quiet", "--config", config, "registry", "stats", "--v2",
         "--format", "json", "--diagnostic-format", "json", "--cue-file",
         module / "testdata/events/registry.cue"],
        cwd=cwd, env=env, capture_output=True, timeout=20,
    )
    refusal(ambient_file, b"cue export")
    assert marker.read_text() == "hit"
    marker.unlink()
    standard_explicit = stats(ordinary / "weaver", omitted, explicit=True)
    assert standard_explicit.returncode == 0 and decoded(standard_explicit.stdout) == decoded(stock_variants[1].stdout)
    assert not marker.exists()

    # Receipt is an audit record, never the source of runtime authorization.
    old_path = env["PATH"]
    env["PATH"] = f"{sidecar.parent}:{old_path}"
    explicit_success = stats(launcher, omitted, explicit=True)
    env["PATH"] = old_path
    assert explicit_success.returncode == 0 and decoded(explicit_success.stdout) == decoded(stock_variants[1].stdout)
    explicit_warnings = [row["error"] for row in json.loads(explicit_success.stderr)]
    assert {"MissingManifestFileFormat", "FailToResolveDefinition"} == {
        name for warning in explicit_warnings for name in warning
    }
    receipt_path.write_text("{}")
    same_json(stats(launcher, flat), stock_variants[0])
    sidecar.unlink()
    refusal(stats(launcher, flat), b"paired cue")
    check_compatibility_modes(launcher)
    text = stats(launcher, flat, ())
    assert text.returncode == stock_text.returncode == 0 and text.stdout == stock_text.stdout
    check_overrides(launcher, "paired-without-cue")
    shutil.copyfile(dummy, sidecar)
    sidecar.chmod(0o755)
    receipt["cueSha256"] = lock["file_sha"](sidecar)
    receipt_path.write_text(json.dumps(receipt))
    refusal(stats(launcher, flat), b"digest")
    check_compatibility_modes(launcher)
    assert not marker.exists(), "ambient or substituted CUE was executed"

print("Paired activation, exact JSON, scoped warnings, overrides, quiet admission, no fallback and forged receipt passed")
