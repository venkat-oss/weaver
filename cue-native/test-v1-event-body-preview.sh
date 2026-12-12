#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
: "${WEAVER_SEMCONV_V140:?set the pinned SemConv fixture checkout}"
exec python3 - "${1:-}" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

mode = sys.argv[1]
assert mode in ("", "--direct-only"), mode
candidate = None if mode else str(Path(os.environ["WEAVER_CLI"]).resolve(strict=True))
stock = os.environ.get("WEAVER", "weaver")
cue = os.environ.get("CUE", "cue")
pinned = "7fe537301d17919af7d7eb65b32e9be35da2c497"
root = Path.cwd()
untouched = subprocess.check_output(["git", "-C", os.environ["WEAVER_SEMCONV_V140"], "show",
                                     f"{pinned}:model/browser/events.yaml"])
assert hashlib.sha256(untouched).hexdigest() == "6e3f86d981c8cd0eb274496ac8a3306a081389e84736b64259f3867f18b82cc1"
assert subprocess.check_output([stock, "--version"]) == b"weaver 0.29.0\n"
name_line = b"    name: browser.web_vital\n"

with tempfile.TemporaryDirectory(prefix="weaver-v1-body-preview-") as temp:
    scratch = Path(temp)
    config = scratch / "empty.toml"
    config.touch()
    model = scratch / "model"
    model.mkdir()
    event = model / "browser events.yaml"
    event.write_bytes(untouched)
    (model / "manifest.yaml").write_text("file_format: definition_manifest/2.0\n"
                                       "schema_url: https://example.test/browser/1.0.0\n"
                                       "stability: development\n")
    env = {**os.environ, "CUE_REGISTRY": "none", "CUE_CACHE_DIR": str(scratch / "cue-cache"),
           "NO_COLOR": "1"}

    def run(*argv):
        return subprocess.run(argv, env=env, capture_output=True, timeout=20)

    def preview(path, *args):
        if candidate:
            return run(candidate, "--quiet", "--config", config, "registry", "check",
                       "--cue-v1-event-body-preview", path, "--diagnostic-format", "json", *args)
        staged = scratch / "authored.cue"
        result = run(cue, "import", "-f", "-p", "registry", "--list", "-l", "_v1BodyPreviewDocuments:",
                     "yaml:", path, "-o", staged)
        if result.returncode != 0:
            return result
        return run(cue, "export", root / "cue-native/registry.cue", root / "cue-native/v1-event-body-preview.cue",
                   staged, "-t", f"source_path={path}", "-e", "v1EventBodyPreview")

    def refused(path, text=None, *args):
        result = preview(path, *args)
        assert result.returncode != 0 and not result.stdout, result
        if text:
            assert text.encode() in result.stderr, result
        assert b"weaver.cue/v1-event-body-preview/1" not in result.stderr, result

    resolved = run(stock, "--quiet", "--config", config, "registry", "resolve", "-r", model,
                   "--v2=false", "--skip-policies", "--format", "json", "--diagnostic-format", "json")
    assert resolved.returncode == 0 and not resolved.stderr, resolved
    stock_event, = json.loads(resolved.stdout)["groups"]
    actual = preview(event)
    assert actual.returncode == 0 and not actual.stderr, actual
    receipt = json.loads(actual.stdout)
    assert set(receipt) == {"receipt_version", "source", "projection_loss"}
    assert receipt["receipt_version"] == "weaver.cue/v1-event-body-preview/1"
    assert receipt["source"]["format"] == "definition/1" and receipt["source"]["path"] == str(event)
    authored = receipt["source"]["event"]
    assert authored["id"] == stock_event["id"] and authored["name"] == stock_event["name"]
    assert authored["body"] == stock_event["body"]
    assert [field["id"] for field in authored["body"]["fields"]] == ["name", "value", "delta", "id"]
    assert receipt["projection_loss"] == {
        "code": "legacy_event_body_unrepresentable_v2",
        "event_name": "browser.web_vital", "pointer": "/groups/0/body", "target_format": "resolved/2.0",
        "omitted_paths": ["registry.events[].body", "refinements.events[].body"],
        "disposition": "publication_refused",
        "message": "V2 cannot represent the body of browser.web_vital. No package was written.",
    }
    assert event.read_bytes() == untouched

    old_import = run("./cue-native/import-mixed.sh", "--with-sources", event)
    assert old_import.returncode == 1 and not old_import.stdout and b"legacy_event_body_unrepresentable_v2" in old_import.stderr, old_import

    assert untouched.count(name_line) == 1
    prefix_body = untouched.replace(name_line, b"    prefix: legacy.browser.event\n")
    prefix_no_body = prefix_body.partition(b"    body:\n")[0]
    bad = scratch / "bad.yaml"
    for data, text in [
        (prefix_body, "requires an explicit event name"),
        (prefix_no_body, None),
        (untouched.replace(b"      type: map\n", b"      type: wrong\n"), None),
        (untouched.replace(b"    body:\n", b"    unknown_preview_field: true\n    body:\n", 1), None),
        (untouched.replace(b"      type: map\n", b"      unknown_preview_field: true\n      type: map\n", 1), None),
        (untouched.replace(b"        - id: delta\n", b"        - id: delta\n          unknown_preview_field: true\n", 1), None),
        (untouched.replace(b"        - id: delta\n", b"        - id: value\n"), "duplicate V1 event body field ID"),
        (untouched.replace(b"            - id: inp\n", b"            - id: lcp\n"), "duplicate V1 event body enum member ID"),
        (untouched.replace(b'          examples: [0.2]\n', b'          examples: ["wrong"]\n'), None),
        (untouched + b"---\n" + untouched, None),
    ]:
        bad.write_bytes(data)
        refused(bad, text)
    if candidate:
        # Identical duplicate keys are not necessarily errors in cue import.
        # The actual preview CLI uses the shared strict lexical YAML preflight.
        bad.write_bytes(untouched.replace(name_line, 2 * name_line))
        refused(bad, "duplicate")
        refused(event, "does not accept registry", "--skip-policies")
        refused(event, "does not accept registry", "--v2")
        alias = scratch / "alias.yaml"
        alias.symlink_to(event)
        refused(alias, "regular V1 YAML event definition")

print("Verified authored V1 browser body readback and explicit unpublishable V2 projection (no package route).")
PY
