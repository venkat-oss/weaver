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
import mmap
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

default = Path(os.environ["WEAVER_LEGACY_CLI"]).resolve(strict=True)
engine_free = Path(os.environ["WEAVER_ENGINE_FREE_CLI"]).resolve(strict=True)
assert not default.samefile(engine_free), "require distinct default and all-off artifacts"
stock = Path(shutil.which(os.environ.get("WEAVER", "weaver"))).resolve(strict=True)
assert stock not in (default, engine_free), "require a separate stock artifact"
assert subprocess.check_output([stock, "--version"], text=True).strip() == "weaver 0.29.0"

assets = sorted(path for path in Path("defaults/diff_templates").rglob("*") if path.is_file())
assert len(assets) == 6, assets
with default.open("rb") as baseline, engine_free.open("rb") as restricted:
    with mmap.mmap(baseline.fileno(), 0, access=mmap.ACCESS_READ) as full, \
         mmap.mmap(restricted.fileno(), 0, access=mmap.ACCESS_READ) as minimized:
        for path in assets:
            payload = path.read_bytes()
            assert payload and full.find(payload) >= 0, f"default artifact missing {path}"
            assert minimized.find(payload) < 0, f"all-off artifact still embeds {path}"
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

    def diff(binary, *args, cfg=config, cwd=None, env=None, v2=True):
        return subprocess.run(
            [binary, "--quiet", "--config", cfg, "registry", "diff", f"--v2={str(v2).lower()}",
             "--diagnostic-format", "json", *args],
            cwd=cwd, env=env, capture_output=True, timeout=25,
        )

    legacy = ("-r", fixture / "head", "--baseline-registry", fixture / "base")
    custom = ("--format", "json", "--templates", override.parent)
    stock_custom = diff(stock, *legacy, *custom)
    assert stock_custom.returncode == 0, stock_custom
    assert stock_custom.stdout.strip() == b"override=1.1.0", stock_custom
    default_custom = diff(default, *legacy, *custom)
    assert (default_custom.returncode, default_custom.stdout, default_custom.stderr) == (
        stock_custom.returncode, stock_custom.stdout, stock_custom.stderr
    ), (stock_custom, default_custom)
    stock_ansi = diff(default, *legacy)
    assert stock_ansi.returncode == 0 and b"1.1.0" in stock_ansi.stdout, stock_ansi

    # Use a simple add for stock parity; the richer native fixture also
    # exercises the intentional legacy/native rename-note distinction below.
    simple = {}
    for side, version in (("base", "1.0.0"), ("head", "1.1.0")):
        path = tmp / f"simple-{side}"
        path.mkdir()
        (path / "manifest.yaml").write_text(
            f"file_format: definition_manifest/2.0\nschema_url: https://example.test/diff/{version}\n"
            "stability: stable\n"
        )
        (path / "model.yaml").write_text(
            "file_format: definition/2\nmetrics:\n" +
            "  - {name: demo.first, brief: First., instrument: counter, unit: '1', stability: stable}\n" +
            ("  - {name: demo.second, brief: Second., instrument: counter, unit: '1', stability: stable}\n"
             if side == "head" else "")
        )
        simple[side] = path
    simple_legacy = ("-r", simple["head"], "--baseline-registry", simple["base"])

    def structured_value(fmt, data):
        if fmt == "yaml":
            data = subprocess.check_output(
                ["cue", "export", "yaml:", "-"], input=data, timeout=25
            )
        return json.loads(data)

    for fmt, filename in (
        ("ansi", "diff.txt"), ("ansi-stats", "diff.txt"), ("markdown", "diff.md"),
        ("json", "diff.json"), ("yaml", "diff.yaml"), ("jsonl", "diff.jsonl"),
        ("mute", None),
    ):
        binaries = (stock, default)
        if fmt in ("ansi", "ansi-stats", "json", "yaml", "jsonl", "mute"):
            binaries += (engine_free,)
        reference = None
        for lane, binary in enumerate(binaries):
            args = (*simple_legacy, "--format", fmt)
            streamed = diff(binary, *args)
            assert streamed.returncode == 0 and not streamed.stderr, streamed
            dest = tmp / f"legacy-{fmt}-{lane}"
            written = diff(binary, *args, "--output", dest)
            assert written.returncode == 0 and not (written.stdout or written.stderr), written
            if filename is None:
                assert not streamed.stdout and not dest.exists(), (fmt, binary)
                file_bytes = b""
            else:
                assert streamed.stdout and sorted(p.name for p in dest.iterdir()) == [filename]
                file_bytes = (dest / filename).read_bytes()
                assert file_bytes
            if fmt in ("json", "yaml", "jsonl"):
                # Serialization of legacy hash maps is not key-order stable.
                # Compare complete typed values, and require one JSONL record.
                if fmt == "jsonl":
                    assert len(streamed.stdout.splitlines()) == len(file_bytes.splitlines()) == 1
                sample = (structured_value(fmt, streamed.stdout), structured_value(fmt, file_bytes))
                assert sample[0] == sample[1]
                assert sample[0]["changes"]["metrics"] == [{"type": "added", "name": "demo.second"}]
            else:
                sample = (streamed.stdout, file_bytes)
            if reference is None:
                reference = sample
            else:
                assert sample == reference, (fmt, binary)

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
        for fmt, cfg in ((("--format", "markdown"), config), (custom, config), ((), configured)):
            for dest in (existing, absent):
                refused = diff(engine_free, *source, *fmt, "--output", dest, cfg=cfg)
                assert refused.returncode == 1 and not refused.stdout, refused
                assert b"Jinja templates are unavailable in this build" in refused.stderr, refused
                assert list(existing.iterdir()) == [sentinel] and sentinel.read_bytes() == old
                assert not absent.exists()

    # The restricted summary receives the full typed resolver comparison:
    # mixed and empty results both match stock, including stdout/file newline
    # distinction and successful replacement of an existing report.
    summary = ("--format", "ansi-stats")
    empty_legacy = ("-r", fixture / "base", "--baseline-registry", fixture / "base")
    for name, source in (("mixed", legacy), ("empty", empty_legacy)):
        expected = diff(stock, *source, *summary)
        actual = diff(engine_free, *source, *summary)
        assert expected.returncode == actual.returncode == 0 and expected.stdout, (expected, actual)
        assert (actual.stdout, actual.stderr) == (expected.stdout, expected.stderr), (expected, actual)
        reference_dir = tmp / f"{name}-summary-stock"
        out_dir = tmp / f"{name}-summary-restricted"
        out_dir.mkdir()
        report = out_dir / "diff.txt"
        report.write_bytes(old)
        reference = diff(stock, *source, *summary, "--output", reference_dir)
        replaced = diff(engine_free, *source, *summary, "--output", out_dir)
        assert reference.returncode == replaced.returncode == 0 and not (reference.stdout or replaced.stdout)
        assert reference.stderr == replaced.stderr and list(out_dir.iterdir()) == [report]
        assert report.read_bytes() == (reference_dir / "diff.txt").read_bytes()
        assert report.read_bytes() + b"\n" == actual.stdout

    old_summary = existing / "diff.txt"
    old_summary.write_bytes(old)
    explicit = (*summary, "--templates", override.parent)
    ambient = tmp / "diff_templates" / "ansi-stats"
    ambient.mkdir(parents=True)
    (ambient / "diff.txt.j2").write_text("not the stock summary")
    cfg_summary = tmp / "summary-custom.toml"
    cfg_summary.write_text(f"[diff]\nformat = \"ansi-stats\"\ntemplates = {json.dumps(str(override.parent))}\n")
    no_cue = tmp / "empty-path"
    no_cue.mkdir()
    failures = (
        (missing_head, summary, {}, b"missing-head"),
        (missing_base, summary, {}, b"missing-base"),
        (legacy, explicit, {}, b"Jinja templates are unavailable"),
        (legacy, summary, {"v2": False}, b"Jinja templates are unavailable"),
        (legacy, (), {"cfg": cfg_summary}, b"Jinja templates are unavailable"),
        (legacy, summary, {"cwd": tmp}, b"Jinja templates are unavailable"),
        (legacy, summary, {"env": {**os.environ, "PATH": str(no_cue)}},
         b"could not run CUE ANSI stats renderer"),
    )
    for source, flags, kwargs, message in failures:
        for dest in (existing, absent):
            rejected = diff(engine_free, *source, *flags, "--output", dest, **kwargs)
            assert rejected.returncode == 1 and not rejected.stdout and message in rejected.stderr, rejected
            assert old_summary.read_bytes() == sentinel.read_bytes() == old and not absent.exists()


    # Ordinary detailed V2 terminal output now shares the same native renderer
    # as an explicit CUE diff, but still consumes the candidate's exact stock
    # compatibility comparison. That may omit the newer canonical rename note.
    for name, source in (("mixed", legacy), ("empty", empty_legacy)):
        expected = diff(default, *source, "--format", "ansi")
        actual = diff(engine_free, *source)
        restarted = diff(engine_free, *source, "--format", "ansi")
        assert expected.returncode == actual.returncode == restarted.returncode == 0
        assert expected.stdout and expected.stdout == actual.stdout == restarted.stdout
        assert expected.stderr == actual.stderr == restarted.stderr
        dest = tmp / f"{name}-detail-restricted"
        dest.mkdir()
        report = dest / "diff.txt"
        report.write_bytes(old)
        written = diff(engine_free, *source, "--output", dest)
        assert written.returncode == 0 and not written.stdout and written.stderr == expected.stderr
        assert list(dest.iterdir()) == [report] and report.read_bytes() + b"\n" == expected.stdout

    # Matching ambient overrides, explicit alternate template roots, and
    # missing CUE or input must not create or clobber reports.
    ambient_detail = tmp / "diff_templates" / "ansi"
    ambient_detail.mkdir()
    (ambient_detail / "diff.txt.j2").write_text("custom detailed format")
    for source, args, kwargs, message in (
        (missing_head, (), {}, b"missing-head"),
        (missing_base, (), {}, b"missing-base"),
        (legacy, ("--templates", override.parent), {}, b"Jinja templates are unavailable"),
        (legacy, (), {"cwd": tmp}, b"Jinja templates are unavailable"),
        (legacy, (), {"v2": False}, b"Jinja templates are unavailable"),
        (legacy, (), {"env": {**os.environ, "PATH": str(no_cue)}}, b"could not run CUE ANSI renderer"),
    ):
        for dest in (existing, absent):
            rejected = diff(engine_free, *source, *args, "--output", dest, **kwargs)
            assert rejected.returncode == 1 and not rejected.stdout and message in rejected.stderr, rejected
            assert old_summary.read_bytes() == sentinel.read_bytes() == old and not absent.exists()

    old_summary.unlink()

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

print("All-off diff: stock V2 detailed ANSI, summary, and structured output match; custom renderers still refuse before effects.")
PY
