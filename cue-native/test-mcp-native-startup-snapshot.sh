#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
exec python3 - "$@" <<'PY'
from contextlib import contextmanager
import copy
import hashlib
import json
import os
from pathlib import Path
from queue import Empty, Queue
import shutil
import subprocess
import sys
import tempfile
from threading import Thread

args = sys.argv[1:]
assert args in ([], ["--stock-only"]), args
stock_only = bool(args)
repo = Path.cwd()
fixture = repo / "cue-native/testdata/events"
legacy = repo / "crates/weaver_mcp/tests/fixtures"
PROTOCOL = "2025-06-18"  # Pinned rmcp 3.12.1 server's supported stdio negotiation.
STOCK_SHA = "480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba"
CUE_SHA = "b1e73b13d87ed1812de7626108324600f478b9b862bc926f9a360ffd01d19297"
QUERY_TOOLS = {
    "search", "get_attribute", "get_metric", "get_span", "get_event",
    "get_entity", "browse_namespace", "get_registry_info",
}
LEGACY_TOOLS = {"live_check", "load_registry"}
SCHEMA = "https://example.test/mcp-freeze/1.0.0"
REQUEST = {
    "output": "findings_only",
    "samples": [{"attribute": {"name": name, "value": value}} for name, value in (
        ("custom.sentinel", "x"), ("custom.blocked", "x"),
        ("app.status", "succeeded"), ("custom.pass", "x"),
    )],
}


def exe(env, fallback=None):
    command = os.getenv(env, fallback)
    assert command, f"{env} must select the built native candidate"
    path = shutil.which(command)
    assert path, command
    return Path(path).resolve(strict=True)


def exact_json(raw):
    def members(pairs):
        result = {}
        for key, value in pairs:
            assert key not in result, f"duplicate JSON key {key!r}"
            result[key] = value
        return result
    return json.loads(raw, object_pairs_hook=members)


stock = exe("WEAVER", "weaver")
cue = exe("CUE", "cue")
assert hashlib.sha256(stock.read_bytes()).hexdigest() == STOCK_SHA
assert hashlib.sha256(cue.read_bytes()).hexdigest() == CUE_SHA
native = None if stock_only else exe("WEAVER_CLI")
if native:
    assert not native.samefile(stock), "native proof cannot run against the stock executable"


@contextmanager
def mcp_process(argv, work, *, env=None):
    with tempfile.TemporaryFile(mode="w+t") as stderr:
        server = subprocess.Popen(argv, cwd=work, env=env, stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, stderr=stderr, text=True, encoding="utf-8")
        lines = Queue()

        def read():
            for line in server.stdout:
                lines.put(line)
            lines.put(None)

        reader = Thread(target=read, daemon=True)
        reader.start()
        serial = 0

        def call(method, params=None, *, notify=False):
            nonlocal serial
            payload = {"jsonrpc": "2.0", "method": method}
            if params is not None:
                payload["params"] = params
            if not notify:
                serial += 1
                payload["id"] = serial
            server.stdin.write(json.dumps(payload) + "\n")
            server.stdin.flush()
            if notify:
                return None
            try:
                frame = lines.get(timeout=20)
            except Empty as e:
                raise AssertionError(f"MCP timeout for {method} id={serial}") from e
            assert frame is not None, f"MCP closed before {method} id={serial}"
            answer = exact_json(frame)
            assert answer.get("jsonrpc") == "2.0" and answer.get("id") == serial, answer
            assert ("result" in answer) != ("error" in answer), answer
            return answer

        try:
            init = call("initialize", {"protocolVersion": PROTOCOL, "capabilities": {},
                "clientInfo": {"name": "weaver-mcp-startup-test", "version": "1"}})["result"]
            assert init["protocolVersion"] == PROTOCOL and "tools" in init["capabilities"], init
            call("notifications/initialized", notify=True)
            tools = call("tools/list", {})["result"]["tools"]
            names = {tool["name"] for tool in tools}
            assert len(names) == len(tools), tools
            yield call, names
            server.stdin.close()
            assert server.wait(timeout=8) == 0, argv
            assert lines.get(timeout=4) is None, "MCP emitted an unsolicited or unparsed output frame"
        except BaseException:
            if server.poll() is None:
                server.kill()
                server.wait(timeout=4)
            stderr.seek(0)
            print(stderr.read(), file=sys.stderr)
            raise
        finally:
            if not server.stdin.closed:
                server.stdin.close()
            reader.join(timeout=4)
            server.stdout.close()


def tool(call, name, payload):
    return call("tools/call", {"name": name, "arguments": payload})


def report(call, name, payload, *, structured=False):
    reply = tool(call, name, payload)["result"]
    assert not reply.get("isError", False), reply
    item, = reply["content"]
    assert item["type"] == "text", reply
    value = exact_json(item["text"])
    if structured:
        assert reply["structuredContent"] == value, reply
    return value


def denied(call, name, payload):
    reply = tool(call, name, payload)
    assert "error" in reply or reply["result"].get("isError") is True, reply
    assert "structuredContent" not in reply.get("result", {}), reply


with tempfile.TemporaryDirectory(prefix="weaver-mcp-immutable-") as temp:
    work = Path(temp)
    settings = work / "weaver.toml"
    settings.touch()
    authored = work / "registry"
    authored.mkdir()
    (authored / "model.yaml").write_bytes((fixture / "model.yaml").read_bytes())
    (authored / "manifest.yaml").write_text(
        f"file_format: definition_manifest/2.0\nschema_url: {SCHEMA}\nstability: stable\n"
    )
    publication = work / "publication.cue"
    publication.write_text(
        f'package registry\npublication: {{schema_url: "{SCHEMA}", stability: "stable"}}\n'
    )
    policy = work / "organization.cue"
    policy.write_text('''package organization
mcpAdvicePolicy: {
    exact: "custom.sentinel": {id: "custom_sentinel", message: "custom sentinel policy fired"}
    denylist: {
        id: "custom_denylisted"
        prefix: "Attribute '"
        suffix: "' is denylisted by custom policy"
    }
}
''')
    data_path = work / "denylist.json"
    data_a = b'{"attributes":[]}\n'
    data_b = (legacy / "data/denylist.json").read_bytes()
    assert exact_json(data_b) == {"attributes": ["custom.blocked"]}
    data_path.write_bytes(data_a)

    def command(binary, *flags):
        return [binary, "--quiet", "--config", settings, "registry", "mcp", *flags]

    def stock_report():
        with mcp_process(command(stock, "-r", authored, "--advice-policies", legacy / "policies",
                                 "--advice-data", data_path), work) as (call, names):
            assert names == QUERY_TOOLS | LEGACY_TOOLS, names
            return report(call, "live_check", REQUEST)

    def replace_with(new):
        candidate = work / "replace-denylist.json"
        candidate.write_bytes(new)
        previous = data_path.stat().st_ino
        candidate.replace(data_path)
        assert data_path.stat().st_ino != previous and data_path.read_bytes() == new

    ref_a = stock_report()
    replace_with(data_b)
    ref_b = stock_report()
    assert ref_a["total_samples_checked"] == ref_b["total_samples_checked"] == len(REQUEST["samples"])
    assert ref_a["samples_with_findings"] == ref_b["samples_with_findings"] == 3
    row_b, = [row for row in ref_b["findings"] if row["name"] == "custom.blocked"]
    additional = {"id": "custom_denylisted", "level": "violation",
                  "message": "Attribute 'custom.blocked' is denylisted by custom policy"}
    assert row_b["findings"].count(additional) == 1, row_b
    exact_difference = copy.deepcopy(ref_b)
    for row in exact_difference["findings"]:
        if row["name"] == "custom.blocked":
            row["findings"].remove(additional)
    assert exact_difference == ref_a, (ref_a, ref_b)

    if not stock_only:
        replace_with(data_a)
        wrapper_dir = work / "instrumented-bin"
        wrapper_dir.mkdir()
        wrapper = wrapper_dir / "cue"
        wrapper.write_text('''#!/bin/sh
if [ -e "$TEST_MCP_WARM_BARRIER" ]; then
    printf '%s\\n' warm >>"$TEST_MCP_CUE_LAUNCHES"
    exit 96
fi
printf '%s\\n' startup >>"$TEST_MCP_CUE_LAUNCHES"
exec "$TEST_MCP_REAL_CUE" "$@"
''')
        wrapper.chmod(0o700)
        flags = ("--cue-file", fixture / "registry.cue", "--cue-file", publication,
                 "--cue-advice-policy-file", policy, "--cue-advice-data-file", data_path)

        def native_case(label, oracle, *, swap=False):
            launches, barrier = work / f"{label}-cue.log", work / f"{label}-warm"
            env = {**os.environ, "PATH": str(wrapper_dir) + os.pathsep + os.environ["PATH"],
                   "TEST_MCP_REAL_CUE": str(cue), "TEST_MCP_CUE_LAUNCHES": str(launches),
                   "TEST_MCP_WARM_BARRIER": str(barrier)}
            with mcp_process(command(native, *flags), work, env=env) as (call, names):
                assert names == QUERY_TOOLS | {"cue_live_check"}, names
                assert not names & LEGACY_TOOLS, names
                startup = launches.read_bytes()
                assert startup and set(startup.splitlines()) == {b"startup"}, startup
                # All requests below run after initialization with CUE made
                # unlaunchable. A warm attempt is logged *before* it fails.
                barrier.touch()
                initial_info = report(call, "get_registry_info", {})
                assert initial_info["schema_url"] == SCHEMA
                assert report(call, "cue_live_check", REQUEST, structured=True) == oracle
                if swap:
                    replace_with(data_b)
                for name, payload in (
                    ("live_check", REQUEST),
                    ("load_registry", {"registry": str(authored)}),
                    ("cue_live_check", {**REQUEST, "output": "full"}),
                    ("cue_live_check", {**REQUEST, "samples": REQUEST["samples"] + [
                        {"attribute": {"name": "unterminated", "value": "invalid"}}
                    ]}),
                ):
                    denied(call, name, payload)
                assert report(call, "cue_live_check", REQUEST, structured=True) == oracle
                assert report(call, "get_registry_info", {}) == initial_info
                assert launches.read_bytes() == startup, launches.read_bytes()
            assert launches.read_bytes() == startup, launches.read_bytes()
            print(f"{label}: {len(startup.splitlines())} cold CUE launches, zero warm launches")

        native_case("A-before-and-after-replacement", ref_a, swap=True)
        assert data_path.read_bytes() == data_b
        native_case("B-fresh-startup", ref_b)

        def refused_before_stdio(*argv, reason):
            init = {"jsonrpc": "2.0", "method": "initialize", "id": 1, "params": {
                "protocolVersion": PROTOCOL, "capabilities": {},
                "clientInfo": {"name": "early-refusal", "version": "1"},
            }}
            result = subprocess.run(command(native, *argv), cwd=work,
                                    input=(json.dumps(init) + "\n").encode(),
                                    capture_output=True, timeout=20)
            assert result.returncode != 0 and not result.stdout, result
            assert reason.encode() in result.stderr, result

        refused_before_stdio("--cue-advice-policy-file", policy, reason="requires explicit --cue-file")
        refused_before_stdio(*flags, "--advice-data", data_path, reason="does not accept legacy advice")
        data_path.write_bytes(b'{"attributes":[],"attributes":[]}\n')
        refused_before_stdio(*flags, reason="duplicate field")
        data_path.write_bytes(data_b)
        alias = work / "policy-alias.cue"
        alias.symlink_to(policy.resolve())
        refused_before_stdio("--cue-file", fixture / "registry.cue", "--cue-file", publication,
                             "--cue-advice-policy-file", alias, reason="without symlinks")
        assert data_path.read_bytes() == data_b

if stock_only:
    print("Pinned stock reference verified: valid A/B differ by one finding. No candidate ran.")
else:
    print("Built native MCP stdio matched pinned stock A/B with immutable same-process plan and no warm CUE launches.")
PY
