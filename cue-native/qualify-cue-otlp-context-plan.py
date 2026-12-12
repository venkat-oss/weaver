#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Opt-in offline CUE plan qualification against real pinned stock OTLP/HTTP."""
import copy
import hashlib
import json
import os
from pathlib import Path
import runpy
import shutil
import struct
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent
FIXTURE = ROOT / "testdata/context-plan-oracle"
STOCK_SHA256 = "480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba"
ORACLE = runpy.run_path(str(ROOT / "test-otlp-http-cli.py"))
f = ORACLE["field"]


def attr(row):
    if row["type"] == "int":
        value = f(3, row["value"] & ((1 << 64) - 1))
    else:
        assert row["type"] == "string", row
        value = f(1, row["value"].encode())
    return f(1, row["name"].encode()) + f(2, value)


def wire(row):
    resource = f(1, b"".join(f(1, attr(item)) for item in row["resource"]["attributes"]))
    sc = row["scope"]
    scope = f(1, f(1, sc["name"].encode()) + f(2, sc["version"].encode())
              + b"".join(f(3, attr(item)) for item in sc["attributes"]))
    scope += f(3, sc["schema_url"].encode())
    signal = row["signal"]
    if signal["kind"] == "span":
        assert signal["span_kind"] == "internal", signal
        body = f(1, bytes.fromhex(signal["trace_id"])) + f(2, bytes.fromhex(signal["span_id"]))
        body += f(5, signal["name"].encode()) + f(6, 1)
        route = "/v1/traces"
    else:
        assert signal["kind"] == "gauge", signal
        point, value = signal["point"], signal["point"]["value"]
        if value["kind"] == "as_int":
            assert type(value["data"]) is int, value
            numeric = b"\x31" + struct.pack("<q", value["data"])
        else:
            assert value["kind"] == "as_double" and type(value["data"]) is float, value
            numeric = b"\x21" + struct.pack("<d", value["data"])
        body = f(1, signal["name"].encode()) + f(3, signal["unit"].encode())
        body += f(5, f(1, b"\x19" + struct.pack("<Q", point["end_time_unix_nano"]) + numeric))
        route = "/v1/metrics"
    return route, f(1, resource + f(2, scope + f(2, body)))


def stock_projection(path, binary, authored, rows):
    registry = path / "registry"
    registry.mkdir(exist_ok=True)
    (registry / "manifest.yaml").write_text(
        "file_format: definition_manifest/2.0\nschema_url: https://example.test/scope-frontier/1.0.0\n"
        "stability: stable\n"
    )
    (registry / "model.yaml").write_text(
        "file_format: definition/2\nmetrics:\n  - "
        + json.dumps(dict(name=authored["gaugeName"], unit=authored["gaugeUnit"],
                          instrument="gauge", stability="stable", brief="Checkout gauge.",
                          requirement_level="recommended"))
        + "\n"
    )
    config = path / "weaver.toml"
    config.touch()
    command = [
        binary, "--config", config, "registry", "live-check", "-r", registry,
        "--v2", "--skip-policies", "--input-source", "otlp", "--input-format", "json",
        "--format", "json", "--fail-on", "none", "--otlp-grpc-address", "127.0.0.1",
        "--otlp-grpc-port", "0", "--otlp-http-port", "0", "--admin-port", "0",
        "--inactivity-timeout", "15",
    ]
    out, err = path / "out", path / "err"
    with out.open("wb") as stdout, err.open("wb") as stderr:
        proc = subprocess.Popen(command, cwd=path, stdout=stdout, stderr=stderr)
        try:
            _, http, admin = ORACLE["listener_ports"](proc, err)
            for row in rows:
                route, payload = wire(row)
                ORACLE["request"](http, "POST", route, 200, payload, ORACLE["PROTOBUF"])
            assert ORACLE["admin_json"](admin, "POST", "/stop") == {"state": "stopped", "report": False}
            assert proc.wait(timeout=15) == 0, err.read_text()
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=5)
    decoder = json.JSONDecoder()
    remainder = out.read_text().strip()
    stream = []
    while remainder:
        value, end = decoder.raw_decode(remainder)
        stream.append(value)
        remainder = remainder[end:].lstrip()
    assert stream[-1]["total_entities_by_type"] == {
        "instrumentation_scope": 3, "resource": 3, "data_point": 2,
        "metric": 2, "span": 1, "attribute": 6,
    }
    projection = []
    for sample in stream[:-1]:
        kind, = sample
        body = sample[kind]
        if kind in ("resource", "instrumentation_scope"):
            cleaned = {key: value for key, value in body.items() if key != "live_check_result"}
            cleaned["attributes"] = [
                {key: attr_value for key, attr_value in item.items() if key != "live_check_result"}
                for item in cleaned["attributes"]
            ]
        elif kind == "span":
            cleaned = {key: body[key] for key in ("name", "kind", "trace_id", "span_id")}
        else:
            assert kind == "metric", sample
            cleaned = {key: body[key] for key in ("name", "unit", "instrument")}
            point, = body["data_points"]
            cleaned.update({key: point[key] for key in ("value", "end_time")})
        projection.append({kind: cleaned})
    return projection


def export(cue, path, payload):
    filename = path / "inputs.json"
    filename.write_bytes(payload)
    return subprocess.run([cue, "export", FIXTURE / "context-plan.cue", filename, "-e", "plan"],
                          capture_output=True, timeout=10)


def project(cue, path, payload):
    result = export(cue, path, payload)
    assert result.returncode == 0, result.stderr.decode()
    plan = json.loads(result.stdout)
    source = json.loads(payload)
    assert plan["verdict"] == "ready" and plan["transportAdmission"] is False
    assert plan["authority"] == source["authored"]
    assert plan["occurrences"] == source["observed"]
    assert [item["ordinal"] for item in plan["occurrences"]] == [0, 1, 2]
    assert all(type(row["scope"]["attributes"][0]["value"]) is int for row in plan["occurrences"])
    return plan


def delete(obj, key):
    del obj[key]


def refusals(cue, path, data):
    controls = {
        "missing authority": lambda d, o: delete(d, "authored"),
        "missing authored scope version": lambda d, o: delete(d["authored"], "scopeVersion"),
        "wrong destination": lambda d, o: d["authored"].update(destination="live-listener"),
        "wrong scope schema": lambda d, o: o[1]["scope"].update(schema_url="https://example.test/other"),
        "missing observed scope schema": lambda d, o: delete(o[1]["scope"], "schema_url"),
        "missing observed resource identity": lambda d, o: delete(o[1]["resource"]["attributes"][0], "value"),
        "missing observed ordinal": lambda d, o: delete(o[1], "ordinal"),
        "missing observed resource": lambda d, o: delete(o[1], "resource"),
        "missing observed type": lambda d, o: delete(o[1]["signal"]["point"]["value"], "kind"),
        "same context but duplicated ordinal": lambda d, o: o[1].update(ordinal=2),
        "collapsed repeated context": lambda d, o: o.pop(1),
        "outside authored metric": lambda d, o: o[2]["signal"].update(name="lab.other.gauge"),
        "integer encoded as double": lambda d, o: o[1]["signal"]["point"]["value"].update(data=9007199254740993.0),
        "double encoded as integer": lambda d, o: o[2]["signal"]["point"]["value"].update(data=9007199254740992),
        "signed integer overflow": lambda d, o: o[1]["signal"]["point"]["value"].update(data=2**63),
        "fractional nanosecond": lambda d, o: o[2]["signal"]["point"].update(end_time_unix_nano=4.5),
        "extra unmodeled resource data": lambda d, o: o[2]["resource"].update(schema_url="https://example.test/other"),
    }
    for name, mutate in controls.items():
        altered = copy.deepcopy(data)
        mutate(altered, altered["observed"])
        result = export(cue, path, json.dumps(altered).encode())
        assert result.returncode != 0 and not result.stdout and result.stderr, (name, result)
    print(f"{len(controls)} malformed or unauthorized observations refused without plan bytes")


def main():
    cue = ORACLE["executable"]("CUE", "cue")
    stock = ORACLE["executable"]("WEAVER", "weaver")
    # Resolve the exact file we hash before starting it from a temporary cwd.
    stock = shutil.which(stock)
    assert stock, "set WEAVER to the pinned stock Weaver artifact"
    stock = Path(stock).resolve()
    with stock.open("rb") as stream:
        assert hashlib.file_digest(stream, "sha256").hexdigest() == STOCK_SHA256, stock
    version = subprocess.check_output([cue, "version"], text=True)
    assert version.splitlines()[0] == "cue version v0.17.1", version
    raw = subprocess.check_output([cue, "export", FIXTURE / "input.cue"], timeout=10)
    data = json.loads(raw)
    with tempfile.TemporaryDirectory(prefix="weaver-cue-context-plan-") as dirname:
        path = Path(dirname)
        changed = copy.deepcopy(data)
        changed["observed"][1]["scope"]["attributes"][0]["value"] += 1
        for payload, scope_count in (
            (raw, 9007199254740993),
            (json.dumps(changed).encode(), 9007199254740994),
        ):
            source = json.loads(payload)
            expected = stock_projection(path, stock, source["authored"], source["observed"])
            actual = project(cue, path, payload)["stockProjection"]
            assert actual == expected, (actual, expected)
            assert tuple(next(iter(row)) for row in actual) == (
                "resource", "instrumentation_scope", "span",
                "resource", "instrumentation_scope", "metric",
                "resource", "instrumentation_scope", "metric",
            )
            for stream in (actual, expected):
                values = [row["metric"]["value"] for row in stream if "metric" in row]
                assert list(map(type, values)) == [int, float]
                assert values == [9007199254740993, 9007199254740992.0]
                counts = [stream[i]["instrumentation_scope"]["attributes"][0]["value"] for i in (1, 4, 7)]
                assert all(type(value) is int for value in counts)
                assert counts == [9007199254740993, scope_count, 9007199254740993]
                assert all(stream[i]["metric"]["end_time"] == "2025-12-10T20:00:00.000000001+00:00"
                           for i in (5, 8))
        print("9 selected pinned-stock rows agree, including isolated scope edit and exact gauge types")
        refusals(cue, path, data)


if __name__ == "__main__":
    main()
