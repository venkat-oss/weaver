#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Exercise native span-only OTLP on real loopback sockets."""

import json
import os
from pathlib import Path
import runpy
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent.parent
ORACLE = runpy.run_path(str(ROOT / "cue-native/test-otlp-http-cli.py"))
FIXTURE = ORACLE["FIXTURE"]
HOST = ORACLE["HOST"]
PROTOBUF = ORACLE["PROTOBUF"]
request = ORACLE["request"]
trace_request = ORACLE["trace_request"]
field = ORACLE["field"]
admin_json = ORACLE["admin_json"]
listener_ports = ORACLE["listener_ports"]
candidate = ORACLE["executable"]("WEAVER_CLI", str(ROOT / "target/debug/weaver"))
stock = ORACLE["executable"]("WEAVER", "weaver")


def cue_model(path):
    model = path / "registry.cue"
    input_bytes = subprocess.check_output(
        [
            os.environ.get("CUE", "cue"), "export",
            str(ROOT / "cue-native/registry.cue"), str(ROOT / "cue-native/import-v2.cue"),
            str(FIXTURE / "registry/model.yaml"), "-l", "source:", "-e", "registry",
        ]
    )
    projected = path / "registry.json"
    projected.write_bytes(input_bytes)
    subprocess.run(
        [os.environ.get("CUE", "cue"), "import", "-p", "registry", "-l", "registry:",
         str(projected), "-o", str(model)], check=True
    )
    return model


def argv(binary, native, model, publication):
    command = [
        binary, "--config", str(FIXTURE / "matcher.toml"), "registry", "live-check",
        "--v2", "--skip-policies", "--input-source", "otlp", "--input-format", "json",
        "--format", "json", "--otlp-grpc-port", "0", "--otlp-http-port", "0",
        "--admin-port", "0", "--inactivity-timeout", "30", "--fail-on", "violation",
    ]
    if native:
        return command + [
            "--cue-otlp-spans", "--cue-skip-live-advice", "--cue-file", str(model),
            "--cue-file", str(publication),
        ]
    return command + ["-r", str(FIXTURE / "registry")]


def documents(data):
    decoder = json.JSONDecoder()
    remainder = data.strip()
    while remainder:
        value, end = decoder.raw_decode(remainder)
        yield value
        remainder = remainder[end:].lstrip()


def run_trace(path, binary, label, model, publication, *, native=False, capacity=False):
    stderr = path / f"{label}.err"
    stdout = path / f"{label}.out"
    with stderr.open("wb") as err, stdout.open("wb") as out:
        process = subprocess.Popen(argv(binary, native, model, publication), cwd=path,
                                   stdout=out, stderr=err)
        try:
            _, http, admin = listener_ports(process, stderr)
            assert admin_json(admin, "GET", "/health") == {"status": "ready"}
            data = trace_request()
            if native:
                # All three rejections precede admission. In particular, an
                # empty valid protobuf body is *not* a supported trace export.
                array_attribute = field(1, b"demo.checkout.id") + field(2, field(5, b""))
                array_span = (field(1, bytes(range(16))) + field(2, bytes(range(8)))
                              + field(5, b"bad-array") + field(9, array_attribute))
                for route, wire in (
                    ("/v1/logs", b""),
                    ("/v1/traces", b""),
                    ("/v1/traces", data + data),
                    ("/v1/traces", field(1, field(2, field(2, array_span)))),
                ):
                    request(http, "POST", route, 400, wire, PROTOBUF)
            if native and not capacity:
                original = model.read_bytes()
                # Replacing the original after the listener binds must not
                # affect matcher hydration or the built-in advisor's result.
                model.write_bytes(b"not valid CUE")
            accepted = 64 if capacity else 1
            for _ in range(accepted):
                assert request(http, "POST", "/v1/traces", 200, data, PROTOBUF) == (
                    PROTOBUF, b"",
                )
            if capacity:
                request(http, "POST", "/v1/traces", 429, data, PROTOBUF)
            assert admin_json(admin, "POST", "/stop") == {"state": "stopped", "report": False}
            assert process.wait(timeout=15) == 1
            if native and not capacity:
                model.write_bytes(original)
            outputs = list(documents(stdout.read_text()))
            assert len(outputs) == accepted + 1, outputs
            return outputs
        except Exception as exc:
            raise AssertionError(f"{label}: {exc}\n{stderr.read_text(errors='replace')}") from exc
        finally:
            if process.poll() is None:
                process.kill()
                process.wait(timeout=5)


def refusals(path, model, publication):
    for args, message in (
        (["--otlp-grpc-address", "0.0.0.0"], b"require loopback address"),
        (["--inactivity-timeout", "0"], b"require a 1"),
        (["--output", "http"], b"requires built-in JSON on stdout"),
        (["--no-stream"], b"streaming JSON"),
    ):
        command = argv(candidate, True, path / "absent.cue", publication)
        if args[0] == "--inactivity-timeout":
            command[command.index(args[0]) + 1] = args[1]
        else:
            command.extend(args)
        result = subprocess.run(command, cwd=path, capture_output=True, timeout=15, check=False)
        assert result.returncode == 1 and message in result.stderr, result
        assert b"listener started on" not in result.stderr and result.stdout == b"", result


def main():
    assert subprocess.check_output([stock, "--version"], text=True).strip() == "weaver 0.29.0"
    with tempfile.TemporaryDirectory(prefix="weaver-cue-otlp-") as directory:
        path = Path(directory)
        model = cue_model(path)
        publication = path / "publication.cue"
        publication.write_text('package registry\npublication: schema_url: "https://test.example/live-check/1.0.0"\n')
        expected = json.loads((FIXTURE / "otlp-trace-report.json").read_text())
        stock_output = run_trace(path, stock, "stock", model, publication)
        assert stock_output == expected["samples"] + [expected["statistics"]], stock_output
        if os.environ.get("WEAVER_OTLP_STOCK_ONLY") != "1":
            actual = run_trace(path, candidate, "native", model, publication, native=True)
            assert actual == stock_output, actual
            value = actual[0]["span"]["attributes"][0]["value"]
            assert type(value) is int and value == ORACLE["INT64"], value
            capacity = run_trace(path, candidate, "capacity", model, publication, native=True, capacity=True)
            assert capacity[:-1] == [actual[0]] * 64
            assert capacity[-1]["total_entities"] == actual[-1]["total_entities"] * 64
            refusals(path, model, publication)
    print("Loopback OTLP scalar-span stream matched the pinned stock fixture in qualified lanes.")


if __name__ == "__main__":
    main()
