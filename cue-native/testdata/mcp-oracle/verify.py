#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Stock/native MCP query parity over the actual CLI's stdio protocol."""
import json
import os
from pathlib import Path
from queue import Empty, Queue
import subprocess
import sys
import tempfile
from threading import Thread

repo = Path(sys.argv[1]).resolve()
stock = os.environ.get("WEAVER", "weaver")
native = os.environ.get("WEAVER_CLI", "target/debug/weaver")
url = "https://example.test/mcp/1.0.0"
fixture = repo / "cue-native/testdata/events"
query_tools = {
    "search", "get_attribute", "get_metric", "get_span", "get_event",
    "get_entity", "browse_namespace", "get_registry_info",
}
unavailable = {"live_check", "load_registry"}
queries = {
    "get_registry_info": {},
    "browse_namespace": {"prefix": "app"},
    "get_attribute": {"key": "app.status"},
    "get_event": {"name": "app.completed"},
    "search": {"query": "app", "type": "event", "stability": "stable"},
}

def command(binary, cfg, *args):
    return [binary, "--quiet", "--config", str(cfg), "registry", "mcp", *map(str, args)]

def messages(args, is_native=False):
    with tempfile.TemporaryFile(mode="w+t") as errors:
        server = subprocess.Popen(args, cwd=repo, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=errors, text=True, encoding="utf-8")
        lines = Queue()

        def read_stdout():
            for line in server.stdout:
                lines.put(line)
            lines.put(None)

        reader = Thread(target=read_stdout, daemon=True)
        reader.start()
        serial = 0

        def call(method, parameters=None, notification=False):
            nonlocal serial
            message = {"jsonrpc": "2.0", "method": method}
            if parameters is not None:
                message["params"] = parameters
            if not notification:
                serial += 1
                message["id"] = serial
            server.stdin.write(json.dumps(message) + "\n")
            server.stdin.flush()
            if notification:
                return None
            try:
                line = lines.get(timeout=15)
            except Empty as e:
                raise AssertionError(f"MCP response timed out for {method}") from e
            assert line is not None, f"MCP server closed stdout while handling {method}"
            answer = json.loads(line)
            assert answer["jsonrpc"] == "2.0" and answer["id"] == serial, answer
            return answer

        try:
            handshake = call("initialize", {
                "protocolVersion": "2025-06-18", "capabilities": {},
                "clientInfo": {"name": "weaver-mcp-test", "version": "1"},
            })["result"]
            assert handshake["protocolVersion"] == "2025-06-18"
            assert "tools" in handshake["capabilities"]
            if is_native:
                assert all(name not in handshake["instructions"] for name in unavailable)
            call("notifications/initialized", notification=True)
            listed = call("tools/list", {})["result"]["tools"]
            assert {tool["name"] for tool in listed} == (
                query_tools if is_native else query_tools | unavailable), listed
            values = {}
            for name, parameters in queries.items():
                response = call("tools/call", {"name": name, "arguments": parameters})
                result = response["result"]
                assert not result["isError"], result
                content, = result["content"]
                assert content["type"] == "text", content
                values[name] = json.loads(content["text"])
            if is_native:
                for name, parameters in (
                    ("live_check", {"samples": []}),
                    ("load_registry", {"registry": "/unavailable-local-registry"}),
                ):
                    response = call("tools/call", {"name": name, "arguments": parameters})
                    assert "error" in response or response["result"].get("isError"), response
            server.stdin.close()
            assert server.wait(timeout=5) == 0
            assert lines.get(timeout=5) is None, "Unexpected extra response on protocol stdout"
            return values
        finally:
            if server.poll() is None:
                server.kill()
                server.wait(timeout=3)
            server.stdin.close()
            reader.join(timeout=3)
            server.stdout.close()
            if sys.exc_info()[0] is not None:
                errors.seek(0)
                print(errors.read(), file=sys.stderr)

def semantic(value):
    if isinstance(value, list):
        return [semantic(item) for item in value]
    if not isinstance(value, dict):
        return value
    # The CUE registry has no authored YAML path to report.
    return {key: semantic(item) for key, item in value.items()
            if not (key == "provenance" and set(item) == {"path"})}

def refused(args, expected):
    result = subprocess.run(args, cwd=repo, input="", capture_output=True, text=True, timeout=15)
    assert result.returncode != 0 and not result.stdout and expected in result.stderr, result

with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    config = root / "config.toml"
    config.write_text("", encoding="utf-8")
    source = root / "source"
    source.mkdir()
    (source / "manifest.yaml").write_text(
        f"file_format: definition_manifest/2.0\nschema_url: {url}\nstability: stable\n",
        encoding="utf-8")
    (source / "model.yaml").write_bytes((fixture / "model.yaml").read_bytes())
    publication = root / "publication.cue"
    publication.write_text(
        f'package registry\npublication: {{schema_url: "{url}", stability: "stable"}}\n',
        encoding="utf-8")
    native_flags = ["--cue-file", fixture / "registry.cue", "--cue-file", publication]

    reference = messages(command(stock, config, "-r", source))
    observed = messages(command(native, config, *native_flags), is_native=True)
    assert reference["get_registry_info"].pop("registry") == str(source)
    assert observed["get_registry_info"].pop("registry") == url
    assert semantic(reference) == semantic(observed), (reference, observed)
    assert observed["get_registry_info"] == {
        "schema_url": url, "dependencies": [], "attributes": 1, "metrics": 0,
        "spans": 0, "events": 2, "entities": 0,
    }
    assert observed["browse_namespace"]["attributes"][0]["key"] == "app.status"
    assert observed["get_attribute"]["examples"] == ["succeeded", "failed"]
    binding, = observed["get_event"]["attributes"]
    assert binding["key"] == "app.status" and binding["examples"] == "succeeded"
    assert binding["requirement_level"] == "required"
    stable, = observed["search"]["results"]
    assert stable["name"] == "app.completed" and stable["result_type"] == "event"

    # These failures must occur before starting JSON-RPC or invoking a loader.
    rejected = command(native, config, *native_flags)
    refused([*rejected, "--advice-policies", "builtin://otel.rego"], "does not accept legacy advice")
    refused(command(native, config, "--cue-file", fixture / "registry.cue"), "publication")
    bad = root / "invalid.cue"
    bad.write_text(
        'package registry\nregistry: events: "app.completed": attributes: "app.absent": requirement_level: "required"\n',
        encoding="utf-8")
    refused([*rejected, "--cue-file", str(bad)], "app.absent")
    dep = root / "dependency.cue"
    dep.write_text("""package registry
let provider = "https://provider.example/schemas/1.0.0"
registry: attribute_dependency: provider
dependencyInputs: attributeProvider: {
    schema_url: provider
    attributes: "provider.mode": {
        type: "string"
        brief: "Provider mode."
        stability: "stable"
        examples: "example"
    }
}
""", encoding="utf-8")
    refused([*rejected, "--cue-file", str(dep)], "registries without dependencies")
