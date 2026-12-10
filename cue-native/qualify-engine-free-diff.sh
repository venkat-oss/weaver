#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Run against separately preserved actual default and all-three-off artifacts.
set -eu
cd "$(dirname "$0")/.."
: "${WEAVER_LEGACY_CLI:?provide the absolute default CLI path}"
: "${WEAVER_ENGINE_FREE_CLI:?provide the absolute all-off CLI path}"
export WEAVER_LEGACY_CLI WEAVER_ENGINE_FREE_CLI TERM=dumb NO_COLOR=1
exec python3 - <<'PY'
import json
import os
from pathlib import Path
import subprocess
import tempfile

default = Path(os.environ["WEAVER_LEGACY_CLI"]).resolve(strict=True)
engine_free = Path(os.environ["WEAVER_ENGINE_FREE_CLI"]).resolve(strict=True)
assert not default.samefile(engine_free), "require distinct default and all-off artifacts"
fixture = Path("cue-native/testdata/diff").resolve()
old = b"preserve the previous report\n"

with tempfile.TemporaryDirectory(prefix="weaver-engine-free-diff-") as path:
    tmp = Path(path)
    config = tmp / "empty.toml"
    config.write_text("")
    override = tmp / "templates" / "json"
    override.mkdir(parents=True)
    (override / "weaver.yaml").write_text(
        "templates:\n  - template: custom.txt.j2\n    filter: .\n    application_mode: single\n"
    )
    (override / "custom.txt.j2").write_text("override={{ctx.head.semconv_version}}\n")

    def diff(binary, *args, cfg=config):
        return subprocess.run(
            [binary, "--quiet", "--config", cfg, "registry", "diff", "--v2",
             "--diagnostic-format", "json", *args],
            capture_output=True, timeout=25,
        )

    legacy = ("-r", fixture / "head", "--baseline-registry", fixture / "base")
    custom = ("--format", "json", "--templates", override.parent)
    stock_custom = diff(default, *legacy, *custom)
    assert stock_custom.returncode == 0, stock_custom
    assert stock_custom.stdout.strip() == b"override=1.1.0", stock_custom
    stock_ansi = diff(default, *legacy)
    assert stock_ansi.returncode == 0 and b"1.1.0" in stock_ansi.stdout, stock_ansi

    # An unavailable renderer is diagnosed whether the current or old source is
    # absent or both are valid. The default build still reports its source error.
    missing_head = ("-r", tmp / "missing-head", "--baseline-registry", fixture / "base")
    missing_base = ("-r", fixture / "head", "--baseline-registry", tmp / "missing-base")
    for source in (missing_head, missing_base):
        default_error = diff(default, *source, *custom)
        assert default_error.returncode == 1 and not default_error.stdout, default_error
        assert b"missing-" in default_error.stderr, default_error
        assert b"Jinja templates are unavailable" not in default_error.stderr, default_error

    existing = tmp / "existing"
    existing.mkdir()
    sentinel = existing / "diff.json"
    sentinel.write_bytes(old)
    absent = tmp / "absent"

    # Effective project configuration, not only the explicit CLI path. An
    # override of builtin JSON must never silently fall back to serializer JSON.
    configured = tmp / "configured.toml"
    configured.write_text(f"[diff]\nformat = \"json\"\ntemplates = {json.dumps(str(override.parent))}\n")
    for source in (legacy, missing_head, missing_base):
        for fmt, cfg in (((), config), (custom, config), ((), configured)):
            for dest in (existing, absent):
                refused = diff(engine_free, *source, *fmt, "--output", dest, cfg=cfg)
                assert refused.returncode == 1 and not refused.stdout, refused
                assert b"Jinja templates are unavailable in this build" in refused.stderr, refused
                assert list(existing.iterdir()) == [sentinel] and sentinel.read_bytes() == old
                assert not absent.exists()

    structured = diff(engine_free, *legacy, "--format", "json")
    assert structured.returncode == 0, structured
    assert json.loads(structured.stdout)["head"] == {"semconv_version": "1.1.0"}

    # Import original model declarations, not stock's resolved result.
    cue_files = []
    for side in ("base", "head"):
        model = fixture / side / "model.yaml"
        data = subprocess.check_output(
            ["cue", "export", "cue-native/registry.cue", "cue-native/import-v2.cue",
             model, "-l", "source:", "-e", "registry"], timeout=25
        )
        schema = next(line.removeprefix("schema_url: ").strip()
                      for line in (fixture / side / "manifest.yaml").read_text().splitlines()
                      if line.startswith("schema_url: "))
        src = tmp / f"{side}.cue"
        src.write_text(f"package registry\nregistry: {data.decode()}\n"
                       f"publication: schema_url: {json.dumps(schema)}\n")
        cue_files.append(src)
    native = ("--cue-file", cue_files[1], "--cue-baseline-file", cue_files[0])
    for fmt in ("ansi", "ansi-stats", "markdown", "json"):
        args = (*native, "--format", fmt)
        expected = diff(default, *args)
        actual = diff(engine_free, *args)
        assert expected.returncode == actual.returncode == 0 and expected.stdout, (expected, actual)
        assert actual.stdout == expected.stdout, fmt
        if fmt == "json":
            assert any(json.loads(actual.stdout)["changes"].values()), actual
        else:
            assert b"1.1.0" in actual.stdout, (fmt, actual)
    default_format = diff(engine_free, *native)
    assert default_format.returncode == 0, default_format
    assert default_format.stdout == diff(engine_free, *native, "--format", "ansi").stdout
    # The legacy ANSI template omits the rename note. The native projection
    # deliberately preserves that canonical metadata, and nothing else differs.
    rename_note = b" (Note: Replaced by `demo.new`.)"
    assert default_format.stdout.count(rename_note) == 1, default_format
    assert default_format.stdout.replace(rename_note, b"", 1) == stock_ansi.stdout

    no_clobber = diff(engine_free, *native, "--format", "json", "--output", existing)
    assert no_clobber.returncode == 1 and not no_clobber.stdout, no_clobber
    assert sentinel.read_bytes() == old

print("All-off diff: native ANSI/summary/Markdown/JSON match default, unavailable legacy renderers fail before source and destination effects.")
PY
