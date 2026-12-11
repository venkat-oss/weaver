#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")"
exec python3 - <<'PY'
import copy
import hashlib
import json
import os
from pathlib import Path
from queue import Queue
import runpy
import subprocess
from tempfile import TemporaryDirectory
from threading import Thread

here = Path.cwd()
oracle = runpy.run_path("staged-dependency-payload-oracle.py")
stock = oracle["executable"](os.environ.get("WEAVER", "weaver"))
cue = oracle["executable"](os.environ.get("CUE", "cue"))
assert oracle["file_sha"](stock) == oracle["LOCK"]["STOCK"], "not pinned stock"
assert subprocess.check_output([cue, "version"], text=True).splitlines()[0] == "cue version v0.17.1"
fixtures = here.parent / "crates/weaver_mcp/tests/fixtures"
model = here / "testdata/events/model.yaml"
schema = "https://example.test/mcp/1.0.0"
samples = [{"attribute": {"name": key, "value": value}} for key, value in [
    ("custom.sentinel", "x"), ("custom.blocked", "x"),
    ("app.status", "succeeded"), ("custom.pass", "x"),
    ("custom.sentinel", "y"),
]]
request = {"output": "findings_only", "samples": samples}
authored = {
    "exact": {"custom.sentinel": {"id": "custom_sentinel", "message": "custom sentinel policy fired"}},
    "denylist": {"id": "custom_denylisted", "prefix": "Attribute '",
                 "suffix": "' is denylisted by custom policy"},
}
content = "package organization\nmcpAdvicePolicy: " + json.dumps(authored)
sentinel = b"preserve\n"

def strict_json(data):
    def object_fields(pairs):
        fields = {}
        for name, value in pairs:
            if name in fields:
                raise ValueError("duplicate JSON field")
            fields[name] = value
        return fields
    return json.loads(data, object_pairs_hook=object_fields)

with TemporaryDirectory(prefix="weaver-mcp-exact-advice-") as tmp:
    work = Path(tmp)
    config = work / "weaver.toml"
    config.touch()
    registry = work / "model"
    registry.mkdir()
    (registry / "model.yaml").write_bytes(model.read_bytes())
    (registry / "manifest.yaml").write_text(
        f"file_format: definition_manifest/2.0\nschema_url: {schema}\nstability: stable\n")
    occupied = work / "occupied"
    occupied.write_bytes(sentinel)
    saved = (occupied.stat().st_ino, occupied.stat().st_mtime_ns)

    def stock_case(extra):
        child = subprocess.Popen([stock, "--quiet", "--config", config, "registry", "mcp", "-r", registry,
            *extra], cwd=work, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, text=True)
        with child:
            lines = Queue()
            def reader():
                for line in child.stdout:
                    lines.put(line)
                lines.put(None)
            Thread(target=reader, daemon=True).start()
            serial = 0
            def call(method, params, notification=False):
                nonlocal serial
                message = {"jsonrpc": "2.0", "method": method, "params": params}
                if not notification:
                    serial += 1
                    message["id"] = serial
                child.stdin.write(json.dumps(message) + "\n")
                child.stdin.flush()
                if not notification:
                    raw = lines.get(timeout=15)
                    assert raw is not None, method
                    answer = json.loads(raw)
                    assert answer["id"] == serial, answer
                    return answer["result"]
            try:
                call("initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                    "clientInfo": {"name": "cue-advice-oracle", "version": "1"}})
                call("notifications/initialized", {}, notification=True)
                assert "live_check" in {tool["name"] for tool in call("tools/list", {})["tools"]}
                values = {}
                for output in ("findings_only", "full"):
                    result = call("tools/call", {"name": "live_check",
                                  "arguments": {**request, "output": output}})
                    item, = result["content"]
                    assert not result.get("isError") and item["type"] == "text", result
                    values[output] = strict_json(item["text"])
                return values
            finally:
                child.stdin.close()
                try:
                    child.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait(timeout=5)

    # The host validates and freezes one canonical snapshot. No request or
    # organization policy can name files or contribute registry declarations.
    snapshot = work / "canonical.cue"
    resolved = subprocess.check_output([cue, "export", here / "registry.cue",
        here / "import-v2.cue", model, "-l", "source:", "-e", "registry"], timeout=20)
    snapshot.write_bytes(b"package registry\nregistry: " + resolved
                         + f'\npublication: {{schema_url: "{schema}", stability: "stable"}}\n'.encode())
    fixed_digest = hashlib.sha256(snapshot.read_bytes()).hexdigest()
    contract = (here / "registry.cue", here / "mcp-exact-advice.cue", snapshot)
    subprocess.run([cue, "vet", "-c", here / "registry.cue", snapshot], check=True, timeout=20)

    def isolate(policy, stage):
        if len(policy.encode()) > 65536:
            raise ValueError("policy input exceeds bound")
        staged = stage / "source.cue"
        staged.write_text(policy)
        normalized = subprocess.check_output([cue, "export", "--out", "json", staged],
            cwd=stage, env=dict(os.environ, CUE_REGISTRY="none", CUE_CACHE_DIR=str(stage / "cache")),
            timeout=20)
        exported = strict_json(normalized)
        if not isinstance(exported, dict) or set(exported) != {"mcpAdvicePolicy"}:
            raise ValueError("expected only mcpAdvicePolicy data")
        return exported["mcpAdvicePolicy"]

    def project(policy, data, incoming, expression, negative=False):
        with TemporaryDirectory(dir=work, prefix="snapshot-") as t:
            stage = Path(t)
            policy_data = isolate(policy, stage)
            values = {
                "_mcpAdvicePolicy": policy_data,
                "_mcpAdviceData": strict_json(data),
                "_mcpAdviceRequest": strict_json(incoming),
            }
            handoff = stage / "host-input.cue"
            handoff.write_text("package registry\n" +
                               "\n".join(f"{key}: {json.dumps(value)}" for key, value in values.items()))
            ctx = dict(cwd=stage, capture_output=True, timeout=20,
                       env=dict(os.environ, CUE_REGISTRY="none", CUE_CACHE_DIR=str(stage / "cache")))
            validated = subprocess.run([cue, "vet", "-c", *contract, handoff], **ctx)
            if negative:
                assert validated.returncode != 0 and not validated.stdout, validated
                return
            assert validated.returncode == 0, validated
            result = subprocess.run([cue, "export", *contract, handoff, "-e", expression], **ctx)
            assert result.returncode == 0, result
            return strict_json(result.stdout)

    no_data = '{"attributes":[]}'
    denylist = (fixtures / "data/denylist.json").read_text()
    for data, extra in ((no_data, ()), (denylist, ("--advice-data", fixtures / "data/denylist.json"))):
        reference = stock_case(("--advice-policies", fixtures / "policies", *extra))
        candidate = project(content, data, json.dumps(request), "mcpExactAdviceReport")
        assert candidate == reference["findings_only"], (candidate, reference)
        typed = project(content, data, json.dumps(request), "mcpExactAdviceEvidence")
        expected = []
        for row in reference["full"]:
            attribute = row["attribute"]
            result = attribute.get("live_check_result") or {}
            expected.append({"name": attribute["name"], "findings": [
                {k: v for k, v in finding.items() if k in ("id", "level", "message", "context")}
                for finding in result.get("all_advice", [])
            ]})
        assert typed == expected, (typed, expected)

    # Public canonical overrides are refused; hidden directives do not
    # survive standalone export, so they cannot reach the host handoff.
    try:
        project(content + "\npublication: schema_url: \"https://example.test/wrong/1.0.0\"",
                no_data, json.dumps(request), "mcpExactAdviceReport")
        raise AssertionError("unexpected outer policy fields")
    except ValueError:
        pass
    hidden = content + "\n_mcpAdviceData: attributes: [\"custom.sentinel\"]"
    assert project(hidden, no_data, json.dumps(request), "mcpExactAdviceReport") == project(
        content, no_data, json.dumps(request), "mcpExactAdviceReport")

    bad_sample = copy.deepcopy(request)
    bad_sample["samples"].append({"attribute": {"name": "custom.invalid", "value": {}}})
    for data, incoming in (
        (no_data, {**request, "output": "full"}),
        (no_data, {"samples": samples}),
        (no_data, {**request, "samples": [{"attribute": {"name": "custom.sentinel"}}]}),
        (no_data, {**request, "path": "/no-such-file"}),
        (no_data, bad_sample),
        (no_data, {**request, "samples": [*samples] * 13}),
        ('{"attributes":["custom.blocked"],"path":"legacy.rego"}', request),
        ('{"attributes":["custom.blocked","custom.blocked"]}', request),
        ('{"attributes":["custom.sentinel"]}', request),
    ):
        project(content, data, json.dumps(incoming), "mcpExactAdviceReport", negative=True)
    assert hashlib.sha256(snapshot.read_bytes()).hexdigest() == fixed_digest
    assert occupied.read_bytes() == sentinel
    assert (occupied.stat().st_ino, occupied.stat().st_mtime_ns) == saved
    assert not list(work.glob("snapshot-*"))
print("Bounded exact-key CUE MCP advice matches pinned stock compact JSON and internal typed findings.")
PY
