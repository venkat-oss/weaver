#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Use separately preserved real build artifacts, not two paths to one binary.
# The restricted artifact may retain Jinja and jq; this gate targets Rego only.
set -eu
cd "$(dirname "$0")/.."
: "${WEAVER_LEGACY_CLI:?set to the default Weaver executable}"
: "${WEAVER_NO_REGO_CLI:?set to an executable built without legacy-rego}"
export WEAVER_LEGACY_CLI WEAVER_NO_REGO_CLI TERM=dumb NO_COLOR=1
python3 - <<'PY'
import json
import mmap
import os
from pathlib import Path
import subprocess
import tempfile

legacy = Path(os.environ["WEAVER_LEGACY_CLI"]).resolve(strict=True)
restricted = Path(os.environ["WEAVER_NO_REGO_CLI"]).resolve(strict=True)
assert not legacy.samefile(restricted), "qualify separate default and restricted builds"

# Inspect the complete embedded source, not a filename, short token, or
# source-tree condition. The default binary is the positive marker control.
bundled_policy = Path("defaults/rego/semconv.rego").read_bytes()
assert bundled_policy, "bundled policy fixture was empty"
for binary, should_embed in ((legacy, True), (restricted, False)):
    with binary.open("rb") as stream, mmap.mmap(stream.fileno(), 0, access=mmap.ACCESS_READ) as data:
        assert (data.find(bundled_policy) >= 0) == should_embed, (
            f"{binary}: semconv.rego whole-source marker expected={should_embed}"
        )

with tempfile.TemporaryDirectory(prefix="weaver-no-rego-") as tmp:
    root = Path(tmp)
    config = root / "config.toml"
    config.write_text("", encoding="utf-8")
    skip_config = root / "skip.toml"
    skip_config.write_text("[policy]\nskip = true\n", encoding="utf-8")
    registry = root / "registry"
    registry.mkdir()
    (registry / "model.yaml").write_bytes(
        Path("cue-native/testdata/events/model.yaml").read_bytes()
    )
    schema_url = "https://example.test/no-rego/1.0.0"
    (registry / "manifest.yaml").write_text(
        f"file_format: definition_manifest/2.0\nschema_url: {schema_url}\nstability: stable\n",
        encoding="utf-8",
    )
    (registry / "guard.rego").write_text(
        'package after_resolution\nimport rego.v1\n'
        'deny contains {"id": "qualification_denial", "level": "violation", "message": "Denial loaded from registry without --policy."} if {\n'
        '    count(data.semconv.entity_refs([{"type": "qualification.entity"}])) == 1\n'
        '}\n',
        encoding="utf-8",
    )

    def cmd(binary, command, *args, cfg=config):
        return subprocess.run(
            [binary, "--quiet", "--config", cfg, *command.split(),
             "--diagnostic-format", "json", *args],
            capture_output=True,
            timeout=20,
        )

    def denied(result, *, finding=None, unavailable=False, reason=None):
        assert result.returncode == 1 and not result.stdout, result
        rows = json.loads(result.stderr)
        if unavailable:
            assert any(row["error"].get("Checker", {}).get("type") == "rego_unavailable"
                       for row in rows), rows
        if finding:
            assert any(row["error"].get("violation", {}).get("id") == finding
                       for row in rows), rows
        if reason:
            assert any(reason in row["diagnostic"]["message"] for row in rows), rows

    pack = ("--v2", "--resolved-registry-uri", "resolved.yaml")
    resolve = ("--v2", "--format", "json")
    output = root / "package"
    denied(cmd(legacy, "registry package", *pack, "-r", registry, "-o", output),
           finding="qualification_denial")
    assert not output.exists()

    # Check uses policy enforcement by default. Preserve that contract even
    # when both registry locations are missing, before opening either source.
    missing_current = root / "missing-current"
    missing_baseline = root / "missing-baseline"
    for current, baseline in ((missing_current, registry),
                              (registry, missing_baseline)):
        denied(cmd(restricted, "registry check", "--v2", "-r", current,
                   "--baseline-registry", baseline), unavailable=True)

    # Diff declares no_policy regardless of project policy config. The Rego
    # denial embedded in the source must not make this policy-free CLI choose
    # an unavailable evaluator; JSON diff itself needs no optional renderer.
    diff = cmd(restricted, "registry diff", "--v2", "-r", registry,
               "--baseline-registry", registry, "--format", "json")
    assert diff.returncode == 0, diff
    assert isinstance(json.loads(diff.stdout), dict), diff

    # An explicit legacy policy must fail before opening even a missing source.
    # A local directory containing a Rego policy must separately refuse.
    for source in (registry, root / "missing-registry"):
        denied(cmd(restricted, "registry package", *pack, "-r", source, "-o", output,
                   "--policy", registry / "guard.rego"), unavailable=True)
        assert not output.exists()
    output.mkdir()
    sentinel = b"previously verified artifact\n"
    (output / "resolved.yaml").write_bytes(sentinel)
    denied(cmd(restricted, "registry package", *pack, "-r", registry, "-o", output),
           unavailable=True)
    assert {item.name: item.read_bytes() for item in output.iterdir()} == {
        "resolved.yaml": sentinel,
    }

    target = root / "resolved.json"
    target.write_bytes(sentinel)
    denied(cmd(restricted, "registry resolve", *resolve, "-r", registry,
               "-o", target, "--skip-policies=false", cfg=skip_config),
           unavailable=True)
    assert target.read_bytes() == sentinel
    by_config = cmd(restricted, "registry resolve", *resolve, "-r", registry,
                    "-o", target, cfg=skip_config)
    assert by_config.returncode == 0, by_config
    assert json.loads(target.read_bytes())["schema_url"] == schema_url

    # Registry policy skip is not a skip of bundled live advice. Invalid local
    # input gives a negative control: the refusal must be for runtime advice,
    # without creating output or starting an OTLP listener or MCP stdio session.
    live_output = root / "live-output"
    for source in (root / "missing-samples.json", "otlp"):
        denied(cmd(restricted, "registry live-check", "--v2", "-r", registry,
                   "--skip-policies=true", "--input-source", source,
                   "--input-format", "json", "--format", "json", "-o", live_output),
               reason="Legacy live-check advice requires the legacy-rego build feature")
        assert not live_output.exists()
    live_output.mkdir()
    (live_output / "old.json").write_bytes(sentinel)
    denied(cmd(restricted, "registry live-check", "--v2", "-r", registry,
               "--skip-policies=true", "--input-source", "otlp",
               "--format", "json", "-o", live_output),
           reason="Legacy live-check advice requires the legacy-rego build feature")
    assert {item.name: item.read_bytes() for item in live_output.iterdir()} == {
        "old.json": sentinel,
    }
    denied(cmd(restricted, "registry mcp", "-r", root / "missing-registry"),
           reason="Legacy MCP live-check advice requires the legacy-rego build feature")

    # A native policy still actively checks assertions rather than implicitly
    # skipping enforcement in this binary.
    fixture = Path("cue-native/testdata/package-policy")
    published = root / "native-published"
    native_check = ("--v2", "--cue-file", fixture / "registry.cue")
    denied(cmd(restricted, "registry check", *native_check),
           reason="cannot enforce Weaver policies")
    denied(cmd(restricted, "registry check", *native_check,
               "--cue-policy-file", fixture / "policy.cue",
               "--cue-file", fixture / "violations.cue"),
           finding="forbidden_required_metric_attribute")
    checked = cmd(restricted, "registry check", *native_check,
                  "--cue-policy-file", fixture / "policy.cue")
    assert checked.returncode == 0, checked
    native_pack = (*pack, "-o", published,
                   "--cue-file", fixture / "registry.cue",
                   "--cue-file", "cue-native/testdata/package/publication.cue",
                   "--cue-policy-file", fixture / "policy.cue")
    denied(cmd(restricted, "registry package", *native_pack,
               "--cue-file", fixture / "violations.cue"),
           finding="forbidden_required_metric_attribute")
    assert not published.exists()
    allowed = cmd(restricted, "registry package", *native_pack)
    assert allowed.returncode == 0, allowed
    assert (published / "resolved.yaml").is_file()
    assert (published / "manifest.yaml").is_file()

print("Verified bundled policy bytes only in default CLI, no-Rego preflight refusal, explicit skip, and native CUE policy.")
PY
# Keep running the actual native replay and read-only MCP protocol from the
# feature-off executable; the helpers compare only to pinned external stock.
WEAVER_CLI="$WEAVER_NO_REGO_CLI" cue-native/test-live-check-cli.sh
WEAVER_CLI="$WEAVER_NO_REGO_CLI" cue-native/test-mcp-cli.sh
