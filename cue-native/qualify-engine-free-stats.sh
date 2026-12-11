#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
export TERM=dumb NO_COLOR=1
exec python3 - "$@" <<'PY'
"""Check the actual restricted statistics renderer and its no-effect boundary."""
import json
import mmap
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

mode = sys.argv[1:]
assert mode in ([], ["--stock-only"]), mode
repo = Path.cwd()
fixture = repo / "cue-native/testdata/events"
marker = b"ctx.registry.attributes.attribute_count"
sentinel_bytes = b"keep this report\n"


def binary(name, fallback=""):
    found = shutil.which(os.environ.get(name, fallback))
    assert found, name
    return Path(found).resolve(strict=True)


def has_embedded_template(path):
    with path.open("rb") as f, mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ) as payload:
        return payload.find(marker) != -1


stock = binary("WEAVER", "weaver")
assert subprocess.check_output([stock, "--version"], text=True).strip() == "weaver 0.29.0"
assert has_embedded_template(stock)
if not mode:
    legacy = binary("WEAVER_LEGACY_CLI")
    native = binary("WEAVER_ENGINE_FREE_CLI")
    assert not legacy.samefile(native)
    assert has_embedded_template(legacy)
    assert not has_embedded_template(native)


with tempfile.TemporaryDirectory(prefix="weaver-engine-free-stats-") as path:
    root = Path(path)
    config = root / "weaver.toml"
    config.write_text("# Isolate defaults.\n")
    home = root / "home"
    home.mkdir()
    v1 = root / "v1"
    v1.mkdir()
    (v1 / "model.yaml").write_text("""groups:
  - id: registry.demo
    type: attribute_group
    brief: Demo attribute registry.
    stability: stable
    attributes:
      - id: demo.name
        type: string
        brief: Demo attribute.
        stability: stable
""")
    v2 = root / "v2"
    v2.mkdir()
    (v2 / "model.yaml").write_bytes((fixture / "model.yaml").read_bytes())
    (v2 / "manifest.yaml").write_text(
        "file_format: definition_manifest/2.0\nschema_url: https://example.test/schemas/1.0.0\nstability: stable\n"
    )
    templates = root / "custom"
    override = templates / "json"
    override.mkdir(parents=True)
    (override / "weaver.yaml").write_text(
        "templates:\n  - template: custom.txt.j2\n    filter: .\n    application_mode: single\n"
    )
    (override / "custom.txt.j2").write_text("verify-stats={{ctx.version}}\n")
    configured = root / "configured.toml"
    configured.write_text(f"[stats]\nformat = \"json\"\ntemplates = {json.dumps(str(templates))}\n")
    env = {**os.environ, "HOME": str(home), "XDG_CACHE_HOME": str(home / ".cache")}

    def stats(path, source, *args, settings=config, child_env=env):
        return subprocess.run(
            [path, "--quiet", "--config", settings, "registry", "stats",
             "--diagnostic-format", "json", *source, *args],
            cwd=root, env=child_env, capture_output=True, timeout=35,
        )

    def decode(data, fmt):
        if fmt == "yaml":
            encoded = root / "view.yaml"
            encoded.write_bytes(data)
            return json.loads(subprocess.check_output(["cue", "export", encoded],
                                                      cwd=root, timeout=15))
        if fmt == "jsonl":
            assert len(data.splitlines()) == 1
        return json.loads(data)

    def normalize(value):
        # Stock reports event names from a hash map. No other fields are rewritten.
        if value["version"] == "v2":
            names = value["registry"]["events"]["event_names"]
            names.sort()
        return value

    for version, source in (("v1", ("--v2=false", "-r", v1)), ("v2", ("--v2", "-r", v2))):
        custom_flags = ("--format", "json", "--templates", templates)
        text = stats(stock, source)
        assert text.returncode == 0 and b"Stats:" in text.stdout, text
        custom_stock = stats(stock, source, *custom_flags)
        assert custom_stock.returncode == 0 and custom_stock.stdout.strip() == f"verify-stats={version}".encode(), custom_stock
        if not mode:
            assert stats(legacy, source, *custom_flags).stdout == custom_stock.stdout
        for fmt in ("json", "yaml", "jsonl", "mute"):
            reference = stats(stock, source, "--format", fmt)
            assert reference.returncode == 0 and not reference.stderr, reference
            if fmt == "mute":
                assert not reference.stdout
            else:
                expected = normalize(decode(reference.stdout, fmt))
                assert expected["version"] == version
                assert (expected["registry_stats"][0]["group_count"] == 1 if version == "v1"
                        else expected["registry"]["events"]["common"]["count"] == 2)
            if not mode:
                dest = root / f"{version}-{fmt}"
                actual = stats(native, source, "--format", fmt)
                written = stats(native, source, "--format", fmt, "--output", dest)
                assert actual.returncode == written.returncode == 0, (actual, written)
                assert not actual.stderr and not written.stderr and not written.stdout
                if fmt == "mute":
                    assert not actual.stdout and not dest.exists()
                else:
                    art = dest / f"stats.{fmt}"
                    assert list(dest.iterdir()) == [art]
                    assert normalize(decode(actual.stdout, fmt)) == normalize(decode(art.read_bytes(), fmt)) == expected

    variants = [v2]
    for name, model in (
        ("instruments", repo / "cue-native/testdata/instruments/model.yaml"),
        ("http", repo / "crates/weaver_resolver/data/registry-test-v2-1-everything/registry/http.yaml"),
    ):
        variant = root / name
        variant.mkdir()
        (variant / "model.yaml").write_bytes(model.read_bytes())
        variants.append(variant)
    text_cases = [(model.name, "v2", model) for model in variants]
    text_cases.append(("simple-v1", "v1", v1))
    empty_v1 = root / "empty-v1"
    empty_v1.mkdir()
    (empty_v1 / "empty.yaml").write_text("groups: []\n")
    text_cases.append(("empty-v1", "v1", empty_v1))
    for name in ("registry-test-5-metrics", "registry-test-3-extends", "registry-test-14-annotations"):
        model = repo / "crates/weaver_resolver/data" / name / "registry"
        text_cases.append((name, "v1", model))
    if semconv := os.environ.get("WEAVER_SEMCONV_V140"):
        pinned = Path(semconv).resolve(strict=True)
        assert subprocess.check_output(["git", "-C", pinned, "rev-parse", "HEAD"],
                                       text=True, timeout=15).strip() == "7fe537301d17919af7d7eb65b32e9be35da2c497"
        text_cases.append(("semconv-v1.40", "v1", pinned / "model"))
    for name, version, model in text_cases:
        source = ("--v2" if version == "v2" else "--v2=false", "-r", model)
        expected = stats(stock, source)
        structured = stats(stock, source, "--format", "json")
        assert expected.returncode == structured.returncode == 0, (expected, structured)
        context = root / "stats-context.json"
        context.write_bytes(structured.stdout)
        result = subprocess.run(
            ["cue", "export", repo / f"cue-native/legacy-{version}-stats-text.cue", context,
             "-l", "context:", "-e", "statsText", "--out", "text"],
            cwd=root, env={**env, "CUE_REGISTRY": "none"}, capture_output=True, timeout=25,
        )
        assert result.returncode == 0 and result.stdout == expected.stdout, (result, expected)
        stock_dir = root / f"{name}-stock-text"
        expected_file = stats(stock, source, "-o", stock_dir)
        assert expected_file.returncode == 0 and not expected_file.stdout, expected_file
        stock_bytes = (stock_dir / "stats.txt").read_bytes()
        assert stock_bytes + b"\n" == expected.stdout
        if not mode:
            actual = stats(native, source)
            assert actual.returncode == 0 and actual.stdout == expected.stdout and actual.stderr == expected.stderr, actual
            native_dir = root / f"{name}-native-text"
            native_dir.mkdir()
            (native_dir / "stats.txt").write_bytes(sentinel_bytes)
            written = stats(native, source, "-o", native_dir)
            assert written.returncode == 0 and not written.stdout and written.stderr == expected_file.stderr, written
            assert list(native_dir.iterdir()) == [native_dir / "stats.txt"]
            assert (native_dir / "stats.txt").read_bytes() == stock_bytes

    if not mode:
        valid = ("--v2", "-r", v2)
        missing = ("--v2", "-r", root / "missing-model")
        default_error = stats(legacy, missing, "--format", "json", "--templates", templates)
        assert default_error.returncode != 0 and b"missing-model" in default_error.stderr, default_error
        existing, absent = root / "existing", root / "absent" / "output"
        existing.mkdir()
        sentinel = existing / "stats.json"
        sentinel.write_bytes(sentinel_bytes)
        replacement = stats(native, missing, "--output", absent)
        assert replacement.returncode == 1 and not replacement.stdout and b"missing-model" in replacement.stderr, replacement
        assert not absent.parent.exists()
        for source in (valid, missing, ("--v2=false", "-r", v1)):
            for flags, settings in ((("--format", "json", "--templates", templates), config),
                                    (("--templates", templates), config),
                                    ((), configured)):
                for dest in (existing, absent):
                    result = stats(native, source, *flags, "--output", dest, settings=settings)
                    assert result.returncode == 1 and not result.stdout, result
                    assert b"Jinja templates are unavailable in this build" in result.stderr, result
                    assert not absent.parent.exists()
                    assert list(existing.iterdir()) == [sentinel] and sentinel.read_bytes() == sentinel_bytes

        v1_source = ("--v2=false", "-r", v1)
        no_cue = root / "empty-path"
        no_cue.mkdir()
        text_error = existing / "stats.txt"
        text_error.write_bytes(sentinel_bytes)
        for dest in (existing, absent):
            missing_v1 = stats(native, ("--v2=false", "-r", root / "missing-v1"), "--output", dest)
            assert missing_v1.returncode == 1 and not missing_v1.stdout and b"missing-v1" in missing_v1.stderr, missing_v1
            for source in (v1_source, valid):
                missing_cue = stats(native, source, "--output", dest, child_env={**env, "PATH": str(no_cue)})
                assert missing_cue.returncode == 1 and not missing_cue.stdout, missing_cue
                assert b"could not run CUE stats renderer" in missing_cue.stderr, missing_cue
            assert text_error.read_bytes() == sentinel_bytes and not absent.parent.exists()
        text_error.unlink()
        ambient = root / "stats_templates" / "text"
        ambient.mkdir(parents=True)
        (ambient / "stats.txt.j2").write_text("ambient template override")
        for source in (valid, v1_source):
            rejected = stats(native, source, "--output", absent)
            assert rejected.returncode == 1 and not rejected.stdout and b"Jinja templates are unavailable" in rejected.stderr
            assert not absent.parent.exists()
        shutil.rmtree(ambient.parent)

        cue_source = ("--v2", "--cue-file", fixture / "registry.cue")
        for fmt in ("text", "json", "yaml", "jsonl", "mute"):
            expected = stats(legacy, cue_source, "--format", fmt)
            actual = stats(native, cue_source, "--format", fmt)
            assert actual.returncode == expected.returncode == 0, (actual, expected)
            assert actual.stdout == expected.stdout and not actual.stderr, (fmt, actual)
        refused = stats(native, cue_source, "--format", "json", "--output", existing)
        assert refused.returncode == 1 and not refused.stdout, refused
        assert sentinel.read_bytes() == sentinel_bytes

print("Engine-free statistics: exact V1/V2 builtin text and structured output, and template refusals." if not mode
      else "Pinned stock V1/V2 formats, native V1/V2 text projections, and custom renderer control verified.")
PY
