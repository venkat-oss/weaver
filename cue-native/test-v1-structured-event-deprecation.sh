#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
exec python3 - "${1:-}" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

mode = sys.argv[1]
assert mode in ("", "--direct-only")
root = Path.cwd()
stock = Path(shutil.which(os.environ.get("WEAVER", "weaver"))).resolve()
native = None if mode else Path(os.environ["WEAVER_CLI"]).resolve()
cue = os.environ.get("CUE", "cue")
fixture = Path(os.environ["WEAVER_SEMCONV_V140"]).resolve()
pin = "7fe537301d17919af7d7eb65b32e9be35da2c497"
assert subprocess.check_output([stock, "--version"]) == b"weaver 0.29.0\n"


def pinned(relative, digest):
    value = subprocess.check_output(["git", "-C", fixture, "show", f"{pin}:model/rpc/deprecated/{relative}"])
    assert hashlib.sha256(value).hexdigest() == digest
    return value


authored_event = pinned("events-deprecated.yaml", "ab5fadedb58543cac480a9b92990aee7b66dc742d5581efa92df4595fa5e9822")
authored_definitions = pinned("registry-deprecated.yaml", "cecac7441a9a45ce4ec01245e8ed1031a519fe568331b3994c5df5ace1cc5c60")
# Keep stock's group header and exact four reachable attribute rows, not
# unrelated rename targets elsewhere in the deprecated provider file.
providers = (authored_definitions.split(b"      - id: message.type\n", 1)[0]
             + authored_definitions[authored_definitions.index(b"      - id: rpc.message.type\n"):])
assert hashlib.sha256(providers).hexdigest() == "4b194833c1761c685c81bfd964279c183f2e1de4faeadfcfd86d48e992807c00"

with tempfile.TemporaryDirectory(prefix="weaver-v1-rpc-event-deprecation-") as directory:
    work = Path(directory)
    source = work / "source"
    source.mkdir()
    config = work / "empty.toml"
    config.touch()
    event = source / "events-deprecated.yaml"
    attrs = source / "registry-providers.yaml"
    attrs.write_bytes(providers)
    owner = "https://example.test/rpc/1.0.0"
    (source / "manifest.yaml").write_text(
        f"file_format: definition_manifest/2.0\nschema_url: {owner}\nstability: development\n")
    publication = work / "publication.cue"
    publication.write_text(f'package registry\npublication: {{schema_url: "{owner}", stability: "development"}}\n')

    def command(args, ok=True):
        result = subprocess.run(args, cwd=root, env={**os.environ, "GOMAXPROCS": "2", "CUE": cue},
                                timeout=45, capture_output=True)
        assert (result.returncode == 0) == ok, (args, result)
        return result

    def package(binary, output, *flags, ok=True):
        result = command([binary, "--quiet", "--config", config, "registry", "package",
                          "--v2", "--skip-policies", "-r", source, "--resolved-registry-uri", "resolved.yaml",
                          "--diagnostic-format", "json", "-o", output, *flags], ok)
        assert not result.stdout, result
        return result

    def decoded(folder):
        assert sorted(p.name for p in folder.iterdir()) == ["manifest.yaml", "resolved.yaml"]
        return {p.name: json.loads(command([cue, "export", p]).stdout) for p in folder.iterdir()}

    def package_native(output, ok=True):
        if native is not None:
            result = package(native, output, "--cue-v1-directory", ok=ok)
        else:
            prepared = command([root / "cue-native/import-mixed.sh", "--with-sources", event, attrs], ok)
            if not ok:
                assert not prepared.stdout
                return prepared
            normalized = work / "normalized.cue"
            normalized.write_bytes(prepared.stdout)
            result = command([root / "cue-native/package.sh", output, normalized, publication], ok)
        return result

    obsoleted = (b"    deprecated:\n      reason: obsoleted\n"
                 b"      note: Deprecated, no replacement at this time.\n")
    assert authored_event.count(obsoleted) == 1
    renamed = authored_event.replace(obsoleted, b"    deprecated:\n      reason: renamed\n"
                                     b"      renamed_to: rpc.message.next\n")
    replacement = authored_event.split(b"groups:\n", 1)[1].replace(obsoleted, b"")
    replacement = replacement.replace(b"rpc.message\n", b"rpc.message.next\n")
    # Declaration ID and semantic event name are independent in V1.
    replacement = replacement.replace(b"id: event.rpc.message.next\n", b"id: event.rpc.replacement_group\n")
    for label, content, expected in (
        ("untouched", authored_event, {"reason": "obsoleted", "note": "Deprecated, no replacement at this time."}),
        ("omitted-note", authored_event.replace(obsoleted, b"    deprecated:\n      reason: obsoleted\n"),
         {"reason": "obsoleted", "note": "Obsoleted."}),
        ("renamed", renamed + replacement, {"reason": "renamed", "renamed_to": "rpc.message.next",
                                         "note": "Replaced by `rpc.message.next`."}),
    ):
        event.write_bytes(content)
        reference, candidate = work / f"{label}-stock", work / f"{label}-cue"
        package(stock, reference)
        package_native(candidate)
        stock_wire, native_wire = decoded(reference), decoded(candidate)
        assert stock_wire == native_wire, (label, stock_wire, native_wire)
        wire = native_wire["resolved.yaml"]
        base, = [e for e in wire["registry"]["events"] if e["name"] == "rpc.message"]
        alias, = [e for e in wire["refinements"]["events"] if e["id"] == "rpc.message"]
        assert base["deprecated"] == alias["deprecated"] == expected
        assert len(base["attributes"]) == len(alias["attributes"]) == 4
        assert event.read_bytes() == content and attrs.read_bytes() == providers

    # Stock legacy V1 permits this dangling rename during projection. Native
    # validation intentionally retains the canonical exact local target check.
    event.write_bytes(renamed)
    package(stock, work / "dangling-stock")
    absent = work / "refused"
    occupied = work / "untouched-cue"
    before = {p.name: (p.read_bytes(), p.stat().st_ino, p.stat().st_mtime_ns) for p in occupied.iterdir()}
    for output in (absent, occupied):
        rejected = package_native(output, ok=False)
        assert b"renamed_to" in rejected.stderr, rejected
    event.write_bytes(renamed.replace(b"renamed_to: rpc.message.next", b"renamed_to: rpc.replacement_group")
                      + replacement)
    wrong_identity = package_native(absent, ok=False)
    assert b"renamed_to" in wrong_identity.stderr, wrong_identity
    assert not absent.exists()
    assert before == {p.name: (p.read_bytes(), p.stat().st_ino, p.stat().st_mtime_ns) for p in occupied.iterdir()}
    print("V1 structured event deprecation: authentic RPC event, exact stock wire, and native target checks.")
PY
