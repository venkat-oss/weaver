#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Compare real loopback OTLP live-check runs to Weaver v0.29.0."""

import http.client
import json
import os
from pathlib import Path
import re
import struct
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parent.parent
FIXTURE = ROOT / "cue-native/testdata/live-check-oracle"
HOST = "127.0.0.1"
PROTOBUF = "application/x-protobuf"
INT64 = 9007199254740993


def varint(value):
    result = bytearray()
    while value >= 128:
        result.append((value & 127) | 128)
        value >>= 7
    return bytes(result) + bytes([value])


def field(number, value):
    if isinstance(value, int):
        return varint(number << 3) + varint(value)
    return varint(number << 3 | 2) + varint(len(value)) + value


def trace_request():
    # ExportTraceServiceRequest.resource_spans[0].scope_spans[0].spans[0].
    # Attribute is declared string in the registry; send OTLP AnyValue.int_value
    # to make the report expose the original value and the type mismatch.
    attribute = field(1, b"demo.checkout.id") + field(2, field(3, INT64))
    span = (
        field(1, bytes(range(16)))  # trace_id
        + field(2, bytes(range(8)))  # span_id
        + field(5, b"checkout-http")
        + field(6, 1)  # SPAN_KIND_INTERNAL
        + field(9, attribute)
    )
    resource_spans = field(2, field(2, span))
    return field(1, resource_spans)


def request(port, method, path, status, data=None, content_type=None):
    conn = http.client.HTTPConnection(HOST, port, timeout=10)
    try:
        headers = {"Content-Type": content_type} if content_type else {}
        conn.request(method, path, data, headers)
        response = conn.getresponse()
        body = response.read()
        assert response.status == status, (method, path, response.status, body)
        return response.getheader("Content-Type"), body
    finally:
        conn.close()


def admin_json(port, method, path, status=200):
    mime, body = request(port, method, path, status)
    assert mime == "application/json", (path, mime)
    return json.loads(body)


def listener_ports(process, log):
    endpoint = re.escape(HOST) + r":(\d+)"
    patterns = (
        r"OTLP gRPC listener started on " + endpoint,
        r"OTLP HTTP listener started on " + endpoint,
        r"or POST to http://" + endpoint + r"/stop",
    )
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline and process.poll() is None:
        logs = log.read_text(errors="replace")
        matches = [re.search(pattern, logs) for pattern in patterns]
        if all(matches):
            ports = tuple(int(match[1]) for match in matches)
            assert all(ports) and len(set(ports)) == 3, ports
            return ports
        time.sleep(0.02)
    raise AssertionError(f"listener never reported its loopback ports (exit {process.poll()})")


def grpc_export(port, body, grpc_status):
    # One uncompressed gRPC message; the gRPC status can be either in
    # the initial headers (trailers-only failure) or in trailing headers.
    framing = struct.pack(">BI", 0, len(body))
    rpc = "/opentelemetry.proto.collector.trace.v1.TraceService/Export"
    data = subprocess.run(
        [
            "curl", "--disable", "--noproxy", "*", "--silent", "--show-error",
            "--http2-prior-knowledge", "--include", "--max-time", "10",
            "-H", "Content-Type: application/grpc", "-H", "TE: trailers",
            "--data-binary", "@-", f"http://{HOST}:{port}{rpc}",
        ],
        input=framing + body, capture_output=True, timeout=15, check=True,
    ).stdout
    headers, separator, contents = data.partition(b"\r\n\r\n")
    assert separator and headers.startswith(b"HTTP/2 200 "), data
    assert b"\ncontent-type: application/grpc\r\n" in headers + b"\r\n", headers
    if grpc_status == 0:
        assert contents == b"\0\0\0\0\0grpc-status: 0\r\n", data
    else:
        assert contents == b"" and b"\ngrpc-status: 14\r\n" in headers + b"\r\n", data


def observe(binary, temp, label, *, transport="http", config=None, fail_on=None, exit_code=1):
    stderr = temp / f"{label}.stderr"
    stdout = temp / f"{label}.stdout"
    argv = [
        binary, "--config", str(config or FIXTURE / "matcher.toml"), "registry", "live-check",
        "--v2", "--skip-policies", "-r", str(FIXTURE / "registry"),
        "--input-source", "otlp", "--format", "json", "--output", "http",
        "--otlp-grpc-address", HOST, "--otlp-grpc-port", "0",
        "--otlp-http-port", "0", "--admin-port", "0", "--inactivity-timeout", "0",
    ]
    if fail_on is not None:
        argv += ["--fail-on", fail_on]
    with stderr.open("wb") as err, stdout.open("wb") as out:
        process = subprocess.Popen(argv, cwd=temp, stdout=out, stderr=err)
        try:
            grpc, http, admin = listener_ports(process, stderr)
            assert admin_json(admin, "GET", "/health") == {"status": "ready"}
            assert admin_json(admin, "GET", "/report", 409) == {
                "error": "still receiving; POST /stop first",
            }
            data = trace_request()
            path = "/v1/traces"
            if transport == "http":
                request(http, "POST", path, 415, data, "application/json")
                request(http, "POST", path, 400, b"\xff\xff\xff", PROTOBUF)
                assert request(http, "POST", path, 200, data, PROTOBUF) == (PROTOBUF, b"")
            else:
                grpc_export(grpc, data, 0)
            stopped = {"state": "stopped", "report": True}
            assert admin_json(admin, "POST", "/stop") == stopped
            mime, report = request(admin, "GET", "/report", 200)
            assert mime == "application/json", mime
            if transport == "http":
                request(http, "POST", path, 503, data, PROTOBUF)
            else:
                grpc_export(grpc, data, 14)
            assert admin_json(admin, "POST", "/stop") == stopped
            assert request(admin, "GET", "/report", 200) == (mime, report)
            assert process.poll() is None, "the report server exited before shutdown"
            assert admin_json(admin, "POST", "/shutdown") == {"state": "shutting_down"}
            assert process.wait(timeout=15) == exit_code, "wrong exit for the finding threshold"
            assert stdout.read_bytes() == b"", "report leaked to stdout"
            return json.loads(report)
        except Exception as exc:
            raise AssertionError(f"{label}: {exc}\n{stderr.read_text(errors='replace')}") from exc
        finally:
            if process.poll() is None:
                process.kill()
                process.wait(timeout=5)


def refuse_native_listener(binary, temp):
    # Listener switches must be rejected before opening even an absent model.
    result = subprocess.run(
        [
            binary, "--quiet", "--config", str(FIXTURE / "matcher.toml"), "registry",
            "live-check", "--v2", "--skip-policies", "--cue-skip-live-advice", "--cue-file",
            str(temp / "absent.cue"), "--input-source", "otlp", "--format", "json",
            "--output", "http", "--otlp-grpc-address", HOST,
            "--otlp-grpc-port", "0", "--otlp-http-port", "0", "--admin-port", "0",
            "--diagnostic-format", "json",
        ],
        cwd=temp, capture_output=True, timeout=15, check=False,
    )
    assert result.returncode == 1, result
    assert b"CUE replay does not accept OTLP listener options" in result.stderr, result
    assert b"listener started on" not in result.stderr and result.stdout == b"", result


def executable(name, default):
    value = os.environ.get(name, default)
    return str(Path(value).resolve()) if "/" in value else value


def main():
    stock = executable("WEAVER", "weaver")
    candidate = executable("WEAVER_CLI", str(ROOT / "target/debug/weaver"))
    assert subprocess.check_output([stock, "--version"], text=True).strip() == "weaver 0.29.0"
    with tempfile.TemporaryDirectory(prefix="weaver-otlp-http-") as path:
        tmp = Path(path)
        fixture = json.loads((FIXTURE / "otlp-trace-report.json").read_text())

        def compare(report, label):
            assert report == fixture, (label, "differs from the locked report", report)
            attribute = report["samples"][0]["span"]["attributes"][0]
            assert type(attribute["value"]) is int and attribute["value"] == INT64

        if sys.argv[1:] == ["--grpc"]:
            config = tmp / "grpc.toml"
            config.write_text('[live-check]\nfail_on = "none"\n\n'
                              + (FIXTURE / "matcher.toml").read_text())
            for binary, label in ((stock, "stock"), (candidate, "current-legacy")):
                compare(observe(binary, tmp, label + "-config", transport="grpc",
                                config=config, exit_code=0), label)
                compare(observe(binary, tmp, label + "-override", transport="grpc",
                                config=config, fail_on="violation", exit_code=1), label)
            print("Real loopback OTLP/gRPC lifecycle and exit precedence match stock v0.29.0 (legacy only)")
        elif not sys.argv[1:]:
            compare(observe(stock, tmp, "stock", fail_on="violation"), "stock")
            compare(observe(candidate, tmp, "current-legacy", fail_on="violation"), "current-legacy")
            refuse_native_listener(candidate, tmp)
            print("Real loopback OTLP/HTTP lifecycle matches stock v0.29.0 (legacy only)")
        else:
            raise SystemExit("usage: test-otlp-http-cli.py [--grpc]")


if __name__ == "__main__":
    main()
