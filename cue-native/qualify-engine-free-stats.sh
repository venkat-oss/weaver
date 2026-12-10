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

    def stats(path, source, *args, settings=config):
        return subprocess.run(
            [path, "--quiet", "--config", settings, "registry", "stats",
             "--diagnostic-format", "json", *source, *args],
            cwd=root, env=env, capture_output=True, timeout=35,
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

    if not mode:
        valid = ("--v2", "-r", v2)
        missing = ("--v2", "-r", root / "missing-model")
        default_error = stats(legacy, missing, "--format", "json", "--templates", templates)
        assert default_error.returncode != 0 and b"missing-model" in default_error.stderr, default_error
        existing, absent = root / "existing", root / "absent" / "output"
        existing.mkdir()
        sentinel = existing / "stats.json"
        sentinel.write_bytes(sentinel_bytes)
        for source in (valid, missing):
            for flags, settings in (((), config),
                                    (("--format", "json", "--templates", templates), config),
                                    ((), configured)):
                for dest in (existing, absent):
                    result = stats(native, source, *flags, "--output", dest, settings=settings)
                    assert result.returncode == 1 and not result.stdout, result
                    assert b"Jinja templates are unavailable in this build" in result.stderr, result
                    assert not absent.parent.exists()
                    assert list(existing.iterdir()) == [sentinel] and sentinel.read_bytes() == sentinel_bytes

        cue_source = ("--v2", "--cue-file", fixture / "registry.cue")
        for fmt in ("text", "json", "yaml", "jsonl", "mute"):
            expected = stats(legacy, cue_source, "--format", fmt)
            actual = stats(native, cue_source, "--format", fmt)
            assert actual.returncode == expected.returncode == 0, (actual, expected)
            assert actual.stdout == expected.stdout and not actual.stderr, (fmt, actual)
        refused = stats(native, cue_source, "--format", "json", "--output", existing)
        assert refused.returncode == 1 and not refused.stdout, refused
        assert sentinel.read_bytes() == sentinel_bytes

print("Engine-free statistics: pinned stock V1/V2 structured output and pre-discovery template refusals." if not mode
      else "Pinned stock V1/V2 statistics formats and custom renderer control verified.")
PY
