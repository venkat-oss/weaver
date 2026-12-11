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
import re
import shutil
import subprocess
import tempfile

root = Path.cwd()
cue = os.environ.get("CUE", "cue")
stock = os.environ.get("WEAVER", "weaver")
candidate = os.environ.get("WEAVER_CLI")
if candidate:
    candidate = Path(candidate).resolve(strict=True)
pinned = "7fe537301d17919af7d7eb65b32e9be35da2c497"
repo = os.environ["WEAVER_SEMCONV_V140"]
assert subprocess.check_output([stock, "--version"]) == b"weaver 0.29.0\n"
assert subprocess.check_output([cue, "version"]).splitlines()[0] == b"cue version v0.17.1"

def hash_payload(payload):
    return hashlib.sha256(payload).hexdigest()

def read_pin(path):
    return subprocess.check_output(["git", "-C", repo, "show", f"{pinned}:model/gen-ai/{path}"])

def blocks(raw, indent):
    starts = list(re.finditer(rb"(?m)^" + b" " * indent + rb"- id: ([^\r\n ]+)\r?$", raw))
    return {m[1].decode(): raw[m.start():starts[i + 1].start() if i + 1 < len(starts) else len(raw)]
            for i, m in enumerate(starts)}

def select(raw, wrapper, key):
    group = blocks(raw, 2)[wrapper]
    entries = blocks(group, 6)
    return group[:group.index(next(iter(entries.values())))] + entries[key]

events = read_pin("deprecated/events-deprecated.yaml")
assert hash_payload(events) == "58143003d98f2cc12d4659c5dc915fc1ccfcb63b9278dd5d3c90cdf999ea3b52"
dep = read_pin("deprecated/registry-deprecated.yaml")
reg = read_pin("registry.yaml")
deps = (b"groups:\n" + blocks(dep, 2)["gen_ai.common.event.attributes"] +
        select(dep, "registry.gen_ai.deprecated", "gen_ai.system") +
        select(reg, "registry.gen_ai", "gen_ai.provider.name"))
assert hash_payload(deps) == "451a0ef841b1b0add43a60f70bc14a411086981c9c1544fd988066e20b2f8632"
without = b"groups:\n" + b"".join(g.partition(b"    body:\n")[0] for g in blocks(events, 2).values())
assert hash_payload(without) == "5c36ab6e876fda08f97e6fc279307497d698ba5155448e3847dfc8a29269038c"

with tempfile.TemporaryDirectory(prefix="gen-ai-body-preview-") as directory:
    work = Path(directory)
    config = work / "empty.toml"
    config.touch()
    env = {**os.environ, "NO_COLOR": "1", "CUE_REGISTRY": "none", "GOMAXPROCS": "2"}
    if candidate:
        # The CLI adapter invokes "cue" by name. Use the same pinned evaluator
        # as the direct proof, even when CUE names an absolute installed binary.
        binaries = work / "bin"
        binaries.mkdir()
        (binaries / "cue").symlink_to(Path(shutil.which(cue)).resolve(strict=True))
        env["PATH"] = os.pathsep.join([str(binaries), env.get("PATH", os.defpath)])

    def run(*args, ok=True):
        p = subprocess.run(args, cwd=work, env=env, capture_output=True, timeout=15)
        assert (p.returncode == 0) == ok, p
        return p

    def model(name, data):
        path = work / name
        path.mkdir()
        (path / "events.yaml").write_bytes(data)
        (path / "deps.yaml").write_bytes(deps)
        (path / "manifest.yaml").write_text("file_format: definition_manifest/2.0\n"
                                            "schema_url: https://example.test/genai/1.0.0\n"
                                            "stability: development\n")
        return path

    def preview(path, ok=True):
        authored = work / "authored.cue"
        run(cue, "import", "-f", "-p", "registry", "--list", "-l", "_v1BodyPreviewDocuments:",
            "yaml:", path, "-o", authored)
        return run(cue, "export", root / "cue-native/registry.cue",
                   root / "cue-native/v1-event-body-preview.cue", authored,
                   "-t", f"source_path={path}", "-e", "v1EventBodyPreview", ok=ok)

    def cli_preview(path, *args, ok=True):
        return run(candidate, "--quiet", "--config", config, "registry", "check",
                   "--cue-v1-event-body-preview", path, "--diagnostic-format", "json", *args, ok=ok)

    def refused(path):
        assert not preview(path, ok=False).stdout
        if candidate:
            assert not cli_preview(path, ok=False).stdout

    original = model("original", events)
    stripped = model("stripped", without)
    base = [stock, "--quiet", "--config", config, "registry"]
    v1 = json.loads(run(*base, "resolve", "-r", original, "--v2=false", "--skip-policies", "-f", "json").stdout)
    stock_bodies = {g["name"]: g["body"] for g in v1["groups"] if "body" in g}
    for path in (original, stripped):
        run(*base, "package", "-r", path, "--v2", "--skip-policies",
            "--resolved-registry-uri", "resolved.yaml", "-o", work / f"{path.name}-wire")
    for file, digest in {
        "manifest.yaml": "9a9b06c7b60b52825cf21d12acd25099aa20453e738a2038a24650130ebd930f",
        "resolved.yaml": "5968b84377849fc085838a4b95a29c743b31d4a7a591a8d7cb8accdcc1b60af7",
    }.items():
        wire = (work / "original-wire" / file).read_bytes()
        assert wire == (work / "stripped-wire" / file).read_bytes()
        assert hash_payload(wire) == digest
    path = original / "events.yaml"
    expected = json.loads(run(cue, "export", path).stdout)
    before = {p.relative_to(work): p.read_bytes() for p in work.rglob("*.yaml")}
    receipt = json.loads(preview(path).stdout)
    if candidate:
        p = cli_preview(path)
        assert not p.stderr and json.loads(p.stdout) == receipt, p
    assert receipt["receipt_version"] == "weaver.cue/v1-event-body-preview/2"
    assert receipt["source"] == {"format": "definition/1", "path": str(path), "document": expected}
    assert len(expected["groups"]) == 6
    assert list(stock_bodies) and len(stock_bodies) == 5
    assert len(receipt["projection_losses"]) == 5

    def flatten(node):
        yield node
        for child in node.get("fields", []):
            yield from flatten(child)

    sizes = []
    for i, (group, loss) in enumerate(zip(expected["groups"][1:], receipt["projection_losses"]), 1):
        name = group["name"]
        assert group["body"] == stock_bodies[name]
        sizes.append(len(list(flatten(group["body"]))))
        for leaf in flatten(group["body"]):
            if leaf["type"] == "undefined":
                assert all(isinstance(value, str) for value in leaf["examples"])
        assert loss == {
            "code": "legacy_event_body_unrepresentable_v2",
            "event_name": name,
            "pointer": f"/groups/{i}/body",
            "target_format": "resolved/2.0",
            "omitted_paths": ["registry.events[].body", "refinements.events[].body"],
            "disposition": "publication_refused",
            "message": f"V2 cannot represent the body of {name}. No package was written.",
            "reverse_mapping": "unavailable",
        }
    assert sizes == [3, 3, 9, 4, 12]
    assert {p.relative_to(work): p.read_bytes() for p in work.rglob("*.yaml")} == before

    malformed = work / "refused.yaml"
    for source, dest in [
        (b"    name: gen_ai.choice\n", b"    prefix: gen_ai.choice\n"),
        (b"    name: gen_ai.choice\n", b""),
        (b"    type: event\n", b""),
        (b"      id: gen_ai.choice\n", b"      id: different\n"),
        (b"      id: gen_ai.choice\n", b""),
        (b"          type: undefined\n", b"          type: any\n"),
        (b'          examples: ["You\'re a helpful bot"]', b"          examples: [5]"),
        (b"        - id: role\n", b"        - id: content\n"),
        (b"            - id: length\n", b"            - id: stop\n"),
        (b"                - id: arguments\n                  type: undefined\n", b"                - id: arguments\n                  type: map\n"),
        (b"groups:\n", b"file_format: definition/2\ngroups:\n"),
    ]:
        assert source in events, source
        malformed.write_bytes(events.replace(source, dest, 1))
        try:
            refused(malformed)
        except AssertionError:
            raise AssertionError(source) from None
    malformed.write_bytes(events.partition(b"  - id: event.gen_ai.choice\n")[0])
    refused(malformed)
    assert not run(root / "cue-native/import-mixed.sh", "--with-sources", path,
                   original / "deps.yaml", ok=False).stdout
    if candidate:
        # CLI-only strict staging and CLI-only option boundaries are separate
        # from CUE's typed semantic negatives. No native package is emitted.
        name_line = b"    name: gen_ai.choice\n"
        malformed.write_bytes(events.replace(name_line, name_line * 2))
        duplicate = cli_preview(malformed, ok=False)
        assert not duplicate.stdout and b"duplicate" in duplicate.stderr, duplicate
        for flag in ("--skip-policies", "--v2"):
            bad_options = cli_preview(path, flag, ok=False)
            assert not bad_options.stdout and b"does not accept registry" in bad_options.stderr, bad_options
        alias = work / "alias.yaml"
        alias.symlink_to(path)
        bad_path = cli_preview(alias, ok=False)
        assert not bad_path.stdout and b"regular V1 YAML event definition" in bad_path.stderr, bad_path
        output = work / "native-forbidden"
        base_cli = [candidate, "--quiet", "--config", config, "registry", "package"]
        preview_flag = run(*base_cli, "--cue-v1-event-body-preview", path,
                           "-o", output, ok=False)
        assert not preview_flag.stdout and b"unexpected argument" in preview_flag.stderr, preview_flag
        assert not output.exists()
        wire = run(*base_cli, "--v2", "--cue-v1-directory", "-r", original, "--skip-policies",
                   "--resolved-registry-uri", "resolved.yaml", "-o", output,
                   "--diagnostic-format", "json", ok=False)
        assert wire.returncode == 1 and not wire.stdout and not output.exists(), wire
        diagnostics = json.loads(wire.stderr)
        assert any(
            "legacy_event_body_unrepresentable_v2: V1 event body is not representable" in message
            and "events.yaml /groups/1/body; publication refused" in message
            for message in (entry["diagnostic"]["message"] for entry in diagnostics)
        ), diagnostics
        print("Compiled preview matched the typed receipt; canonical package refused the first V1 body without writing.")

    assert path.read_bytes() == events
print("Verified typed full GenAI V1 authoring, ordered loss pointers and no resolved/2 or reverse mapping.")
PY
