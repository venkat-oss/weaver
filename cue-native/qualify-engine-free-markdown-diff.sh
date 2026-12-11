#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Tests actual default and all-engine-off artifacts, never a direct-CUE substitute.
set -eu
cd "$(dirname "$0")/.."
: "${WEAVER_LEGACY_CLI:?provide a default candidate executable}"
: "${WEAVER_ENGINE_FREE_CLI:?provide an all-engine-off candidate executable}"
exec python3 - <<'PY'
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

stock = Path(shutil.which(os.getenv("WEAVER", "weaver"))).resolve(strict=True)
default = Path(os.environ["WEAVER_LEGACY_CLI"]).resolve(strict=True)
restricted = Path(os.environ["WEAVER_ENGINE_FREE_CLI"]).resolve(strict=True)
assert len({(p.stat().st_dev, p.stat().st_ino) for p in (stock, default, restricted)}) == 3
assert hashlib.sha256(stock.read_bytes()).hexdigest() == (
    "480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba"
)
fixed = Path("cue-native/testdata/diff").resolve(strict=True)
with tempfile.TemporaryDirectory(prefix="weaver-engine-free-markdown-diff-") as work:
    temp = Path(work)
    config = temp / "empty.toml"
    config.touch()
    env = {**os.environ, "TERM": "dumb", "NO_COLOR": "1"}
    native_format = ("--format", "markdown")
    sentinel = b"previous report, keep on failure\n"

    def registry(head, baseline):
        return ("-r", head, "--baseline-registry", baseline)

    def run(binary, source, tail=native_format, *, cwd=temp, cfg=config, environ=env, v2=True):
        return subprocess.run(
            [binary, "--quiet", "--config", cfg, "registry", "diff",
             f"--v2={str(v2).lower()}", *source, "--diagnostic-format", "json", *tail],
            cwd=cwd, env=environ, capture_output=True, timeout=20,
        )

    models = {}
    # Valid for stock V2 and deliberately sensitive to ASCII-vs-Unicode folding.
    for side, version, metrics in (
        ("old", "1.0.0", ("demo.base",)),
        ("new", "1.1.0", ("demo.base", "demo.İ", "demo.ia", "demo.i", "demo.É", "demo.é")),
    ):
        directory = temp / side
        directory.mkdir()
        (directory / "manifest.yaml").write_text(
            f"file_format: definition_manifest/2.0\nschema_url: https://example.test/diff/{version}\n"
            "stability: stable\n"
        )
        (directory / "metrics.yaml").write_text("file_format: definition/2\nmetrics:\n" + "".join(
            f"  - {{name: {json.dumps(name, ensure_ascii=False)}, brief: Example., instrument: counter,"
            " unit: '1', stability: stable}\n" for name in metrics
        ))
        models[side] = directory

    # Qualify the stock presentation while locking known legacy behavior
    # separately. No authored presence or JSON/semantic diff is rewritten.
    note_position = "      renamed_to: demo.new\n"
    default_note = b" (Note: Replaced by `demo.new`.)"
    empty_note = b" (Note: )"
    authored_note = b" (Note: Authored rename advice.)"
    scenarios = (
        ("absent", None, default_note, False, None),
        ("null", "null", default_note, False, None),
        ("explicit-empty", '""', empty_note, False, ""),
        ("authored", '"Authored rename advice."', authored_note, True, "Authored rename advice."),
        ("explicit-default", '"Replaced by `demo.new`."', default_note, True, "Replaced by `demo.new`."),
    )
    rename_sources = {}
    for label, source_note, display_note, legacy_displays, kept_note in scenarios:
        head = fixed / "head"
        if source_note is not None:
            head = temp / ("mixed-" + label)
            shutil.copytree(fixed / "head", head)
            model = head / "model.yaml"
            raw = model.read_text()
            assert raw.count(note_position) == 1
            model.write_text(raw.replace(note_position, note_position + f"      note: {source_note}\n"))
        source = registry(head, fixed / "base")
        rename_sources[label] = source
        oracle, legacy, actual = (run(binary, source) for binary in (stock, default, restricted))
        for result in (oracle, legacy, actual):
            assert result.returncode == 0 and not result.stderr and result.stdout, result
        assert oracle.stdout.count(display_note) == 1, oracle
        assert actual.stdout == oracle.stdout
        expected_legacy = oracle.stdout if legacy_displays else oracle.stdout.replace(display_note, b"", 1)
        assert legacy.stdout == expected_legacy
        for lane, binary, expected in (
            ("stock", stock, oracle.stdout), ("default", default, expected_legacy),
            ("alloff", restricted, oracle.stdout),
        ):
            output = temp / f"rename-{label}-{lane}"
            output.mkdir()
            (output / "diff.md").write_bytes(sentinel)
            written = run(binary, source, (*native_format, "--output", output))
            assert written.returncode == 0 and not (written.stdout or written.stderr), written
            assert sorted(path.name for path in output.iterdir()) == ["diff.md"]
            assert (output / "diff.md").read_bytes() + b"\n" == expected
        legacy_json, actual_json = (run(binary, source, ("--format", "json")) for binary in (default, restricted))
        assert legacy_json.returncode == actual_json.returncode == 0
        assert not (legacy_json.stderr or actual_json.stderr)
        renamed, = [row for row in json.loads(actual_json.stdout)["changes"]["metrics"] if row["type"] == "renamed"]
        legacy_renamed, = [row for row in json.loads(legacy_json.stdout)["changes"]["metrics"] if row["type"] == "renamed"]
        assert renamed == legacy_renamed, (renamed, legacy_renamed)
        assert ("note" in renamed, renamed.get("note")) == (kept_note is not None, kept_note), renamed
    mixed = rename_sources["authored"]

    for label, source in (
        ("empty", registry(fixed/"base", fixed/"base")),
        ("mixed", mixed),
        ("unicode", registry(models["new"], models["old"])),
    ):
        streamed = run(stock, source)
        assert streamed.returncode == 0 and not streamed.stderr and streamed.stdout, streamed
        if label == "mixed":
            assert b" (Note: Authored rename advice.)" in streamed.stdout, streamed
        if label == "unicode":
            names = streamed.stdout.decode().split("### Added\n")[1].splitlines()
            assert names[:5] == ["- demo.i", "- demo.ia", "- demo.É", "- demo.é", "- demo.İ"], names
        stock_out = temp / (label + "-stock")
        stock_file = run(stock, source, (*native_format, "--output", stock_out))
        assert stock_file.returncode == 0 and not (stock_file.stdout or stock_file.stderr), stock_file
        reference = (stock_out / "diff.md").read_bytes()
        assert streamed.stdout == reference + b"\n"
        for lane, binary in (("default", default), ("alloff", restricted)):
            actual = run(binary, source)
            assert (actual.returncode, actual.stdout, actual.stderr) == (0, streamed.stdout, b""), actual
            output = temp / f"{label}-{lane}"
            output.mkdir()
            (output / "diff.md").write_bytes(sentinel)
            written = run(binary, source, (*native_format, "--output", output))
            assert written.returncode == 0 and not (written.stdout or written.stderr), written
            assert sorted(path.name for path in output.iterdir()) == ["diff.md"]
            assert (output / "diff.md").read_bytes() == reference

    source = mixed
    custom_root = temp / "other-templates"
    ambient_cwd = temp / "ambient-cwd"
    def write_template(template_root, heading):
        target = template_root / "markdown"
        target.mkdir(parents=True)
        (target / "weaver.yaml").write_text(
            "templates:\n  - template: override.md.j2\n    filter: .\n    application_mode: single\n"
        )
        (target / "override.md.j2").write_text(heading + "={{ctx.head.semconv_version}}\n")
    write_template(custom_root, "explicit")
    write_template(ambient_cwd / "diff_templates", "ambient")
    configured = temp / "configured.toml"
    configured.write_text(f'[diff]\nformat = "markdown"\ntemplates = {json.dumps(str(custom_root))}\n')
    configured_default = temp / "configured-default.toml"
    configured_default.write_text('[diff]\nformat = "markdown"\ntemplates = "diff_templates"\n')
    format_only = temp / "format-only.toml"
    format_only.write_text('[diff]\nformat = "markdown"\n')
    format_config = run(restricted, source, (), cfg=format_only)
    assert format_config.returncode == 0 and not format_config.stderr, format_config
    assert format_config.stdout == run(stock, source).stdout
    present = temp / "existing"
    present.mkdir()
    file = present / "diff.md"
    absent = temp / "absent"

    def fail_without_effects(src, tail, expected, **kwargs):
        for output in (present, absent):
            file.write_bytes(sentinel)
            st = file.stat()
            result = run(restricted, src, (*tail, "--output", output), **kwargs)
            assert result.returncode == 1 and not result.stdout and expected in result.stderr, result
            assert list(present.iterdir()) == [file] and file.read_bytes() == sentinel
            assert file.stat().st_mtime_ns == st.st_mtime_ns and file.stat().st_ino == st.st_ino
            assert not absent.exists()

    for tail, opts, prefix in (
        ((*native_format, "--templates", custom_root), {}, b"explicit=1.1.0"),
        ((), {"cfg": configured}, b"explicit=1.1.0"),
        (native_format, {"cwd": ambient_cwd}, b"ambient=1.1.0"),
        ((*native_format, "--templates", "diff_templates"), {}, b"# Summary of Schema Changes"),
        ((), {"cfg": configured_default}, b"# Summary of Schema Changes"),
    ):
        oracle = run(stock, source, tail, **opts)
        actual = run(default, source, tail, **opts)
        assert oracle.returncode == 0 and oracle.stdout.startswith(prefix), oracle
        assert (actual.returncode, actual.stdout, actual.stderr) == (
            oracle.returncode, oracle.stdout, oracle.stderr
        ), (actual, oracle)
        fail_without_effects(source, tail, b"Jinja templates are unavailable", **opts)

    fail_without_effects(source, native_format, b"Jinja templates are unavailable", v2=False)
    missing_cue = temp / "missing-cue"
    missing_cue.mkdir()
    no_cue_env = {**env, "PATH": str(missing_cue)}
    original = run(stock, source, environ=no_cue_env)
    unchanged = run(default, source, environ=no_cue_env)
    assert original.returncode == unchanged.returncode == 0 and original.stdout == unchanged.stdout
    assert original.stderr == unchanged.stderr
    fail_without_effects(source, native_format, b"could not run CUE Markdown renderer",
                         environ={**env, "PATH": str(missing_cue)})
    invalid_cue = temp / "invalid-cue"
    invalid_cue.mkdir()
    stub = invalid_cue / "cue"
    stub.write_text("#!/bin/sh\nprintf 'intentional renderer failure' >&2\nexit 42\n")
    stub.chmod(0o755)
    fail_without_effects(source, native_format, b"CUE Markdown renderer failed",
                         environ={**env, "PATH": str(invalid_cue)})
    fail_without_effects(registry(temp/"missing-head", fixed/"base"), native_format, b"missing-head")
    fail_without_effects(registry(fixed/"head", temp/"missing-baseline"), native_format, b"missing-baseline")

print("Pinned stock and actual builds: Markdown diff parity, custom dispatch, and no-write refusal.")
print("Known legacy rename-note presentation differences remain explicit; no structured data rewritten.")
PY
