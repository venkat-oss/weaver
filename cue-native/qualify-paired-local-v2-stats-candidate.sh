#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")"
exec python3 - <<'PY'
import copy
import json
import os
from pathlib import Path
import resource
import runpy
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory

module = Path.cwd()
lock = runpy.run_path(str(module / "locked-stock-graph.py"))
stock = lock["executable"](os.environ.get("WEAVER", "weaver"))
candidate = lock["executable"](os.environ["WEAVER_CLI"])
cue_archive = Path(os.environ["WEAVER_CUE_ARCHIVE"]).resolve(strict=True)
assert lock["file_sha"](stock) == lock["STOCK"]
data = lock["SOURCE"]
authentic = data / "registry-test-v2-dep/group_import_registry/registry"
assert lock["file_sha"](authentic / "manifest.yaml") == "da66915246dda9f576ef485e420a537daa5bdda99cdc1bbbb1c3be0afd5e0af8"
assert lock["file_sha"](authentic / "registry.yaml") == "203535fdd3cf78fcd110bfb5e4edff10c114348aa3f10cceff8d78742728671b"

with TemporaryDirectory(prefix="weaver-typed-stats-candidate-") as temp:
    work = Path(temp)
    paired = work / "paired"
    env = {**lock["ENV"], "GOMAXPROCS": "2", "GOMEMLIMIT": "400MiB", "CUE_REGISTRY": "none"}
    digest = lock["file_sha"](candidate)
    installed = subprocess.run([
        sys.executable, module / "install-linux-runtime.py", "--target", "amd64",
        "--weaver", candidate, "--weaver-sha256", digest, "--cue-archive", cue_archive, paired,
    ], check=True, capture_output=True, timeout=30)
    assert Path(installed.stdout.decode().strip()) == paired / "weaver"
    receipt = json.loads((paired / "receipt.json").read_text())
    cue = paired / "libexec/cue"
    observed = {
        **receipt,
        "weaverSha256": lock["file_sha"](paired / "libexec/weaver"),
        "cueSha256": lock["file_sha"](cue),
        "launcherSha256": lock["file_sha"](paired / "weaver"),
    }
    assert receipt == observed and digest == observed["weaverSha256"]
    # Test facts use a genuine locally installed pair. This is neither a
    # signature nor evidence that this development binary is a release.
    facts = work / "facts.cue"
    request = dict(explicit_local_directory=False, explicit_v2=True, explicit_json=True,
                   local_yaml_only=True, stdout_only=True, diagnostics_stderr=True,
                   no_policy=True, no_overrides=True)
    pair = dict(profile="paired_candidate", expected=receipt, observed=observed)
    absent = dict(profile="unchanged")

    def stage(invocation, qualification, result=None, refusal=None):
        facts.write_text(
            "package statscandidate\nqualificationPlan: " +
            json.dumps(dict(input=invocation, qualification=qualification)) +
            ("" if result is None else "\nqualificationEffect: staged: " + json.dumps(result)) + "\n"
        )
        expression = "qualificationPlan.result" if result is None else "qualificationEffect.result"
        got = subprocess.run(
            [cue, "export", module / "local-v2-stats-candidate.cue", facts, "-e", expression],
            cwd=work, env=env, capture_output=True, timeout=10,
        )
        if refusal is not None:
            assert got.returncode != 0 and not got.stdout and refusal.encode() in got.stderr, got
            return
        assert got.returncode == 0 and not got.stderr, got
        return json.loads(got.stdout)

    builtin = dict(request, explicit_json=False, explicit_v2=False, local_yaml_only=False)
    explicit = dict(request, explicit_local_directory=True)
    assert stage(builtin, absent) == stage(request, absent) == {"route": "unchanged"}
    assert stage(request, pair) == {"route": "paired_candidate"}
    assert stage(explicit, absent) == stage(explicit, pair) == {"route": "explicit"}
    wrong_runtime = copy.deepcopy(pair)
    wrong_runtime["observed"]["launcherSha256"] = "0" * 64
    stage(request, wrong_runtime, refusal="runtime identity mismatch")
    for forbidden in ("explicit_v2", "explicit_json", "local_yaml_only", "stdout_only",
                      "diagnostics_stderr", "no_policy", "no_overrides"):
        stage(dict(request, **{forbidden: False}), pair, refusal="requires explicit local V2 JSON stdout")

    config = work / "weaver.toml"
    config.touch()

    def stats(cli, directory, **kwargs):
        flags = ["--cue-local-directory"] if kwargs.get("explicit") else []
        if not kwargs.get("bare"):
            flags += ["--format", "json"]
        return subprocess.run(
            [cli, "--quiet", "--config", config, "registry", "stats", "--v2",
             "--diagnostic-format", "json", "-r", directory, *flags],
            cwd=kwargs.get("cwd", data.parent), env=env, capture_output=True, timeout=15,
        )

    def payload(out):
        data = json.loads(out)
        data["registry"]["events"]["event_names"].sort() # only stock hash-map name order
        return data

    for name in ("explicit-format", "absent-format"):
        source = work / name
        source.mkdir()
        shutil.copyfile(module / "testdata/events/model.yaml", source / "model.yaml")
        (source / "manifest.yaml").write_text(
            ("file_format: definition_manifest/2.0\n" if name == "explicit-format" else "") +
            "schema_url: https://example.test/paired-stats/1.0.0\nstability: stable\n"
        )
        old = stats(stock, source)
        actual = stats(paired / "weaver", source, explicit=True)
        unchanged = stats(paired / "weaver", source)
        assert actual.returncode == old.returncode == unchanged.returncode == 0, (actual, old, unchanged)
        assert payload(actual.stdout) == payload(old.stdout) == payload(unchanged.stdout)
        assert not old.stderr and not unchanged.stderr
        diagnostics = json.loads(actual.stderr)
        expected = [{"FailToResolveDefinition"}]
        if name == "absent-format":
            expected.insert(0, {"MissingManifestFileFormat"})
        assert [set(row["error"]) for row in diagnostics] == expected, diagnostics
        report = actual.stdout.decode()
        outcome = dict(exit_code=0, report=report, diagnostics=diagnostics)
        candidate_effect = stage(request, pair, outcome)
        assert candidate_effect == dict(exit_code=0, stdout=report, diagnostics=[])
        assert stage(explicit, absent, outcome) == dict(exit_code=0, stdout=report, diagnostics=diagnostics)
        stage(request, pair, dict(outcome, diagnostics=[{
            "diagnostic": {"severity": "Error"}, "error": {"Fatal": "not reportable"},
        }]), refusal="Warning")

    # A matching ambient directory *or regular file* selects the older
    # template lane even when the CLI has no --templates argument.
    ambient = work / "ambient"
    target = ambient / "stats_templates" / "json"
    target.mkdir(parents=True)
    (target / "weaver.yaml").write_text(
        "templates:\n  - template: override.txt.j2\n    filter: .\n    application_mode: single\n")
    (target / "override.txt.j2").write_text("AMBIENT-STATS-TEMPLATE\n")
    malformed = work / "malformed"
    entry = malformed / "stats_templates" / "json"
    entry.parent.mkdir(parents=True)
    entry.touch()
    actual_source = work / "explicit-format"
    for cwd, marker in ((ambient, b"AMBIENT-STATS-TEMPLATE\n"), (malformed, b"")):
        stock_custom = stats(stock, actual_source, cwd=cwd)
        legacy_custom = stats(paired / "weaver", actual_source, cwd=cwd)
        assert (stock_custom.returncode, stock_custom.stdout, stock_custom.stderr) == (0, marker, b""), stock_custom
        assert (legacy_custom.returncode, legacy_custom.stdout, legacy_custom.stderr) == (0, marker, b""), legacy_custom
        caught = dict(request, no_overrides=not (cwd / "stats_templates" / "json").exists())
        assert stage(caught, absent) == {"route": "unchanged"}
        stage(caught, pair, refusal="requires explicit local V2 JSON stdout")
    print("Matching ambient stats targets stay outside paired native admission.")

    stock_text = stats(stock, work / "explicit-format", bare=True)
    default_text = stats(paired / "weaver", work / "explicit-format", bare=True)
    assert stock_text.returncode == default_text.returncode == 0
    assert stock_text.stdout == default_text.stdout and b"Stats:" in default_text.stdout
    assert stock_text.stderr == default_text.stderr == b""

    broken = work / "broken"
    shutil.copytree(work / "explicit-format", broken)
    model = broken / "model.yaml"
    before = model.read_text()
    assert "ref: app.status" in before
    model.write_text(before.replace("ref: app.status", "ref: app.absent"))
    compatibility = stats(stock, authentic)
    assert compatibility.returncode == 0
    assert json.loads(compatibility.stdout)["registry"]["attribute_groups"]["common"]["count"] == 1
    for source, evidence in ((broken, b"app.absent"), (authentic, b"dependenc")):
        failed = stats(paired / "weaver", source, explicit=True)
        assert failed.returncode != 0 and not failed.stdout and evidence in failed.stderr.lower(), failed
        outcome = dict(exit_code=failed.returncode, diagnostics=json.loads(failed.stderr))
        assert stage(request, pair, outcome) == stage(explicit, absent, outcome) == outcome
        stage(request, pair, dict(outcome, report="must not emit report after failure"), refusal="report")

peak = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss
assert peak < 1024 * 1024
print(f"Installed-pair stats admission/effects: exact stock counts, warning scope, and no report on refusal ({peak} KiB peak).")
PY
