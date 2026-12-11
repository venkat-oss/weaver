#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
: "${WEAVER_SEMCONV_V140:?set the pinned SemConv fixture checkout}"
exec python3 - <<'PY'
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile

here = Path.cwd() / "cue-native"
cue = os.environ.get("CUE", "cue")
pin = "7fe537301d17919af7d7eb65b32e9be35da2c497"
semconv = os.environ["WEAVER_SEMCONV_V140"]
code = b"legacy_event_body_unrepresentable_v2:"
assert subprocess.check_output([cue, "version"]).splitlines()[0] == b"cue version v0.17.1"

def authoring(file, digest):
    data = subprocess.check_output(["git", "-C", semconv, "show", f"{pin}:model/{file}"])
    assert hashlib.sha256(data).hexdigest() == digest
    return data

with tempfile.TemporaryDirectory() as temp:
    work = Path(temp)
    browser = work / "A browser source.yaml"
    genai = work / "B genai source.yaml"
    browser.write_bytes(authoring("browser/events.yaml",
                                  "6e3f86d981c8cd0eb274496ac8a3306a081389e84736b64259f3867f18b82cc1"))
    genai.write_bytes(authoring("gen-ai/deprecated/events-deprecated.yaml",
                                "58143003d98f2cc12d4659c5dc915fc1ccfcb63b9278dd5d3c90cdf999ea3b52"))
    before = {path: path.read_bytes() for path in (browser, genai)}
    env = {**os.environ, "CUE": cue, "GOMAXPROCS": "2"}
    def run(*args, ok):
        p = subprocess.run(args, cwd=work, env=env, capture_output=True, timeout=15)
        assert (p.returncode == 0) == ok, p
        return p
    def assert_boundary(p, path, ordinal):
        assert not p.stdout
        assert p.stderr.count(code) == 1, p
        assert f"{path} /groups/{ordinal}/body; publication refused.".encode() in p.stderr, p
        assert b"checked.groups" not in p.stderr, p

    for marker in ([], ["--with-sources"]):
        for first, second, ordinal in [(browser, genai, 0), (genai, browser, 1)]:
            assert_boundary(run(here/"import-mixed.sh", *marker, first, second, ok=False), first, ordinal)

    for file, digest in (
        ("azure/deprecated/events-deprecated.yaml",
         "99610a54f849165a1c70baddbd62a6bbd258d329a4cfdd1cb7b435e8d02582f3"),
        ("azure/events.yaml",
         "6009a829a8ea2916e4d0e2aad92f184975a87af36adc4a206b0d26ac328626b0"),
    ):
        path = work / "Azure resource event.yaml"
        path.write_bytes(authoring(file, digest))
        assert_boundary(run(here/"import-mixed.sh", "--with-sources", path, ok=False), path, 0)

    # Exercise the same direct CUE entry consumed by explicit directory check,
    # archive and V1-to-V2 packaging, including both source/only-wire intents.
    paths = {}
    decoded = []
    for i, path in enumerate((browser, genai)):
        numbered = f"{i:06d}"
        paths[numbered] = str(path)
        file = work / f"{numbered}.cue"
        run(cue, "import", "-p", "registry", "--list", "-l", "_legacyDirectoryDocuments:",
            "-l", json.dumps(numbered), "yaml:", path, "-o", file, ok=True)
        decoded.append(file)
    context = work / "context.cue"
    for wire in ("false", "true"):
        context.write_text("package registry\n"
                           f"_legacyDirectoryPaths: {json.dumps(paths)}\n"
                           f"_mixedDirectoryWireOnlyPublication: {wire}\n")
        command = (cue, "export", here/"registry.cue", here/"import-mixed.cue",
                   here/"directory-legacy-stage.cue", *decoded, context, "-e", "localLegacyStage")
        assert_boundary(run(*command, ok=False), browser, 0)

    # Precedence: input structure (including other files), then the
    # typed body witness, then loss. A real body must not mask a typo.
    malformed = work / "malformed.yaml"
    for data, detail in (
        (browser.read_bytes().replace(b"    name:", b"    name_typo:", 1), b"name_typo"),
        (browser.read_bytes().replace(b"      type: map", b"      type: mapp", 1), b"mapp"),
        (browser.read_bytes().replace(b"      fields:", b"      fields_typo:", 1), b"fields_typo"),
        (browser.read_bytes() + b"---\n" + browser.read_bytes(), b"expected exactly one YAML document"),
    ):
        malformed.write_bytes(data)
        p = run(here/"import-mixed.sh", "--with-sources", genai, malformed, ok=False)
        assert not p.stdout and code not in p.stderr and detail in p.stderr, p
    malformed.write_bytes(b"groups:\n  - id: event.lab.ordinary\n    type: event\n"
                          b"    name: lab.ordinary\n    stability: development\n"
                          b"    brief: An ordinary event.\n    typo: true\n")
    p = run(here/"import-mixed.sh", "--with-sources", browser, malformed, ok=False)
    assert not p.stdout and code not in p.stderr and b"typo" in p.stderr, p

    not_v1_event = work / "wrong-format.yaml"
    not_v1_event.write_bytes(b"file_format: definition/2\n" + browser.read_bytes())
    p = run(here/"import-mixed.sh", "--with-sources", not_v1_event, ok=False)
    assert not p.stdout and code not in p.stderr, p
    not_v1_event.write_bytes(browser.read_bytes().replace(b"type: event", b"type: attribute_group"))
    p = run(here/"import-mixed.sh", "--with-sources", not_v1_event, ok=False)
    assert not p.stdout and code not in p.stderr, p
    assert {path: path.read_bytes() for path in (browser, genai)} == before

print("Authored V1 bodies refuse export at the first stable source pointer, before evaluating other projection errors.")
PY
