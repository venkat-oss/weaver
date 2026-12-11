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
import re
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

    def mcp_case(binary, flags, *, env=None, native=None):
        child = subprocess.Popen([binary, "--quiet", "--config", config, "registry", "mcp", *flags],
            cwd=work, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, text=True, env=env)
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
                    return answer
            try:
                call("initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                    "clientInfo": {"name": "cue-advice-oracle", "version": "1"}})
                call("notifications/initialized", {}, notification=True)
                tools = {tool["name"] for tool in call("tools/list", {})["result"]["tools"]}
                values = {}
                if native:
                    assert "cue_live_check" in tools and not {"load_registry", "live_check"} & tools
                    native()
                    for name, payload in (
                        ("load_registry", {"registry": "/not-authorized"}),
                        ("live_check", request),
                        ("cue_live_check", {**request, "output": "full"}),
                        ("cue_live_check", {"samples": samples}),
                        ("cue_live_check", {**request, "path": "/not-authorized"}),
                        ("cue_live_check", {**request, "samples": [{"span": {}}]}),
                        ("cue_live_check", {**request, "samples": [{"attribute": {"name": "bad", "value": "x"}}]}),
                        ("cue_live_check", {**request, "samples": [{"attribute": {"name": "app.status", "value": {}, "path": "/not-authorized"}}]}),
                        ("cue_live_check", {**request, "samples": samples * 13}),
                    ):
                        reply = call("tools/call", {"name": name, "arguments": payload})
                        assert ("error" in reply or reply["result"].get("isError")), reply
                        assert "structuredContent" not in reply.get("result", {}), reply
                else:
                    assert "live_check" in tools and "cue_live_check" not in tools
                for output in (("findings_only",) if native else ("findings_only", "full")):
                    answer = call("tools/call", {"name": "cue_live_check" if native else "live_check",
                                  "arguments": {**request, "output": output}})
                    result = answer["result"]
                    item, = result["content"]
                    assert not result.get("isError") and item["type"] == "text", result
                    values[output] = strict_json(item["text"])
                    if native:
                        assert result.get("structuredContent") == values[output], result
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
    plan_contract = (here / "registry.cue", here / "mcp-exact-advice-plan.cue", snapshot)
    contract = (*plan_contract, here / "mcp-exact-advice.cue")
    subprocess.run([cue, "vet", "-c", here / "registry.cue", snapshot], check=True, timeout=20)
    canonical_value = strict_json(subprocess.check_output(
        [cue, "export", here / "registry.cue", snapshot, "-e", "resolvedRegistry"], timeout=20))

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

    def project(policy, data, incoming, expression, negative=False, startup=False):
        with TemporaryDirectory(dir=work, prefix="snapshot-") as t:
            stage = Path(t)
            policy_data = isolate(policy, stage)
            values = {
                "_mcpAdvicePolicy": policy_data,
                "_mcpAdviceData": strict_json(data),
            }
            if not startup:
                values["_mcpAdviceRequest"] = strict_json(incoming)
            if startup:
                values["resolvedRegistry"] = canonical_value
            modules = (here / "mcp-exact-advice-plan.cue",) if startup else contract
            handoff = stage / "host-input.cue"
            handoff.write_text("package registry\n" +
                               "\n".join(f"{key}: {json.dumps(value)}" for key, value in values.items()))
            ctx = dict(cwd=stage, capture_output=True, timeout=20,
                       env=dict(os.environ, CUE_REGISTRY="none", CUE_CACHE_DIR=str(stage / "cache")))
            validated = subprocess.run([cue, "vet", "-c", *modules, handoff], **ctx)
            if negative:
                assert validated.returncode != 0 and not validated.stdout, validated
                return
            assert validated.returncode == 0, validated
            result = subprocess.run([cue, "export", *modules, handoff, "-e", expression], **ctx)
            assert result.returncode == 0, result
            return strict_json(result.stdout)

    # Model the narrow transport adapter: one typed startup plan, no CUE
    # worker, process, caller path, or mutable state in request handling.
    def compact_from_plan(plan, invocation):
        if not isinstance(invocation, dict) or set(invocation) != {"output", "samples"}:
            raise ValueError("expected closed advice request")
        if invocation["output"] != "findings_only":
            raise ValueError("unsupported advice output")
        batch = invocation["samples"]
        limits = plan["limits"]
        if not isinstance(batch, list) or not 1 <= len(batch) <= limits["max_batch"]:
            raise ValueError("advice batch outside bound")
        keys = []
        for sample in batch:
            if not isinstance(sample, dict) or set(sample) != {"attribute"}:
                raise ValueError("expected standalone attribute")
            attr = sample["attribute"]
            if not isinstance(attr, dict) or set(attr) != {"name", "value"}:
                raise ValueError("expected closed string attribute")
            key, value = attr["name"], attr["value"]
            if (not isinstance(key, str) or len(key) > limits["key_max_runes"]
                    or not re.fullmatch(limits["key_pattern"], key)):
                raise ValueError("invalid attribute name")
            if not isinstance(value, str) or len(value) > limits["value_max_runes"]:
                raise ValueError("invalid attribute value")
            keys.append(key)
        fallback = plan["missing"]
        matched = []
        for key in keys:
            if key in plan["by_key"]:
                found = plan["by_key"][key]["findings"]
            else:
                found = [{"id": fallback["id"], "level": fallback["level"],
                          "message": fallback["prefix"] + key + fallback["suffix"]}]
            if found:
                matched.append({"name": key, "findings": found})
        return {"findings": matched, "samples_with_findings": len(matched), "total_samples_checked": len(keys)}

    no_data = '{"attributes":[]}'
    denylist = (fixtures / "data/denylist.json").read_text()
    references = []
    for data, extra in ((no_data, ()), (denylist, ("--advice-data", fixtures / "data/denylist.json"))):
        reference = mcp_case(stock, ("-r", registry, "--advice-policies", fixtures / "policies", *extra))
        references.append(reference)
        candidate = project(content, data, json.dumps(request), "mcpExactAdviceReport")
        assert candidate == reference["findings_only"], (candidate, reference)
        plan = project(content, data, None, "mcpExactAdvicePlan", startup=True)
        assert plan["ready"] is True and "custom.pass" not in plan["by_key"]
        assert compact_from_plan(plan, request) == candidate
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
        if data != no_data:
            project(content, data, None, "mcpExactAdvicePlan", negative=True, startup=True)
        else:
            try:
                compact_from_plan(plan, incoming)
                raise AssertionError("unsupported request passed the transport adapter")
            except ValueError:
                pass
    if cli := os.getenv("WEAVER_CLI"):
        candidate = oracle["executable"](cli)
        path_bin = work / "host-bin"
        path_bin.mkdir()
        cue_wrapper = path_bin / "cue"
        cue_wrapper.write_text('#!/bin/sh\nprintf "cue\\n" >>"$CUE_CALLS"\nexec "$REAL_CUE" "$@"\n')
        cue_wrapper.chmod(0o700)
        log = work / "cue_calls.txt"
        env = dict(os.environ, PATH=str(path_bin) + os.pathsep + os.environ["PATH"],
                   REAL_CUE=str(cue), CUE_CALLS=str(log))
        for i, reference in enumerate(references):
            spec = work / f"startup-{i}.cue"
            spec.write_bytes(snapshot.read_bytes())
            policy = work / f"startup-policy-{i}.cue"
            policy.write_text(content)
            optional = work / f"startup-data-{i}.json"
            optional.write_text(denylist)
            started = []
            def invalidate_originals():
                started.append(log.read_bytes())
                spec.write_text("not a valid CUE file now")
                policy.write_text("not a valid CUE file now")
                optional.write_text("invalid JSON")
            result = mcp_case(candidate, ("--cue-file", spec, "--cue-advice-policy-file", policy,
                              *(("--cue-advice-data-file", optional) if i else ())),
                              env=env, native=invalidate_originals)
            assert result["findings_only"] == reference["findings_only"]
            assert log.read_bytes() == started[0], "CUE called after opening the listener"

        opts = ("--cue-file", snapshot, "--cue-advice-policy-file")
        unusable = work / "unusable.cue"
        unusable.write_text(content + '\nregistry: {}\n')
        only_policy = work / "valid.cue"
        only_policy.write_text(content)
        alias = work / "symlink.cue"
        alias.symlink_to(only_policy)
        duplicate = work / "duplicate.json"
        duplicate.write_text('{"attributes":[],"attributes":["custom.blocked"]}')
        for bad_flags in (
            (*opts, unusable),
            (*opts, alias),
            ("--cue-advice-policy-file", only_policy),
            ("--cue-file", snapshot, "--cue-advice-data-file", duplicate),
            (*opts, only_policy, "--cue-advice-data-file", duplicate),
            (*opts, only_policy, "--advice-policies", fixtures / "policies"),
            (*opts, only_policy, "--advice-data", fixtures / "data/denylist.json"),
        ):
            rejected = subprocess.run([candidate, "--quiet", "--config", config, "registry", "mcp", *bad_flags],
                                      cwd=work, env=env, input=b"", capture_output=True, timeout=15)
            assert rejected.returncode != 0 and not rejected.stdout, rejected
    assert hashlib.sha256(snapshot.read_bytes()).hexdigest() == fixed_digest
    assert occupied.read_bytes() == sentinel
    assert (occupied.stat().st_ino, occupied.stat().st_mtime_ns) == saved
    assert not list(work.glob("snapshot-*"))
print("Bounded exact-key CUE MCP advice matches pinned stock compact JSON and internal typed findings.")
PY
