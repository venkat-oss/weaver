# SPDX-License-Identifier: Apache-2.0
"""Compare complete bounded gauge and cumulative counter streams over loopback."""
import json, math, os, struct, subprocess, sys, tempfile, urllib.request, runpy
from pathlib import Path

counter = sys.argv[1:] == ["--cumulative-counter"]
numeric = counter or sys.argv[1:] == ["--numeric"]
assert numeric or not sys.argv[1:], sys.argv[1:]

ROOT = Path(__file__).resolve().parent.parent
ORACLE = runpy.run_path(str(ROOT / "cue-native/test-otlp-http-cli.py"))
listener_ports = ORACLE["listener_ports"]
stock = ORACLE["executable"]("WEAVER", "weaver")
candidate = ORACLE["executable"]("WEAVER_CLI", str(ROOT / "target/debug/weaver"))
scratch = tempfile.TemporaryDirectory(prefix="weaver-gauge-")
root = Path(scratch.name)
model = root / "registry"
model.mkdir()
(model / "manifest.yaml").write_text("file_format: definition_manifest/2.0\nschema_url: https://test.example/metric-wire/1.0.0\nstability: stable\n")
instrument = "counter" if counter else "gauge"
name = f"lab.{instrument}"
model_text = (f"file_format: definition/2\nmetrics:\n  - name: {name}\n"
              f"    instrument: {instrument}\n    unit: '1'\n    stability: stable\n"
              "    brief: Exact scalar metric.\n    requirement_level: recommended\n")
(model / "model.yaml").write_text(model_text)
config = root / "empty.toml"
config.touch()
native_model = root / "registry.cue"
converter = os.environ.get("CUE", "cue")
projected = root / "registry.json"
projected.write_bytes(subprocess.check_output(
    [converter, "export", str(ROOT / "cue-native/registry.cue"),
     str(ROOT / "cue-native/import-v2.cue"), str(model / "model.yaml"),
     "-l", "source:", "-e", "registry"]
))
subprocess.run([converter, "import", "-p", "registry", "-l", "registry:",
                str(projected), "-o", str(native_model)], check=True)
publication = root / "publication.cue"
publication.write_text('package registry\npublication: schema_url: "https://test.example/metric-wire/1.0.0"\n')


def varint(n):
    out = bytearray()
    while n > 127:
        out.append((n & 127) | 128)
        n >>= 7
    out.append(n)
    return bytes(out)

def field(n, data):
    return varint(n * 8 + 2) + varint(len(data)) + data

def fixed(n, value):
    return varint(n * 8 + 1) + struct.pack("<Q", value)

def metric_export(points, *, temporality=2, monotonic=True, as_gauge=False, scope_extra=b"", unit=b"1"):
    data = b"".join(field(1, point) for point in points)
    wire_kind = 5
    if counter and not as_gauge:
        wire_kind = 7  # Metric.sum
        data += varint(2 * 8) + varint(temporality)
        data += varint(3 * 8) + varint(int(monotonic))
    metric = field(1, name.encode()) + field(3, unit) + field(wire_kind, data)
    return field(1, field(2, field(2, metric) + scope_extra))

def number_point(i, value=None, *, end=None, start=None, extra=b""):
    stamp = 1765396800000000001 + i if end is None else end
    if start is None and counter:
        start = 1765396800000000000
    elif start is None and i == 0:
        start = 0
    point = (b"" if start is None else fixed(2, start)) + fixed(3, stamp)
    if type(value) is int:
        point += varint(6 * 8 + 1) + struct.pack("<q", value)
    elif type(value) is float:
        point += varint(4 * 8 + 1) + struct.pack("<d", value)
    else:
        assert value is None
    return point + extra

def request(i, end=None, extra=b""):
    return metric_export([number_point(i, 9007199254740992 + i, end=end, extra=extra)])

expected_numeric = [
    [-(2**63), -0.0, 9007199254740993, 0.1, math.nextafter(1.0, 2.0)],
    [float.fromhex("0x1.fffffffffffffp+1023"), float.fromhex("0x0.0000000000001p-1022"),
     *[i / -8.0 for i in range(2, 32)]],
]

if counter:
    # Each element is an independent sample in the report; do not infer a
    # cross-export cumulative series from it. Preserve exact numeric types.
    expected_numeric = [
        [0, -0.0, 9007199254740993, 0.1, math.nextafter(1.0, 2.0)],
        [float.fromhex("0x1.fffffffffffffp+1023"),
         float.fromhex("0x0.0000000000001p-1022"), *[i / 8.0 for i in range(2, 32)]],
    ]


def accepted_requests():
    if numeric:
        return [
            metric_export([
                number_point(i, value, start=1765396800000000000 if i == 1 else None)
                for i, value in enumerate(values)
            ])
            for values in expected_numeric
        ]
    return [request(i) for i in range(2)]

def rejected_requests():
    bad_timestamp = request(0, end=1 << 63)
    exemplar = request(0, extra=field(5, b""))
    good = number_point(0, 0.125)
    # A malformed final point must reject the entire request, including its good prefix.
    invalid = [b"", request(0) + request(1), bad_timestamp, exemplar, metric_export([])]
    if numeric:
        for value in (None, math.nan, math.inf, -math.inf):
            invalid.append(metric_export([good, number_point(1, value)]))
        invalid.append(metric_export([good, number_point(1, 1.25, start=1765396800000000003)]))
        invalid.append(metric_export([good] * 33))
        if counter:
            invalid.extend([
                metric_export([good], temporality=1),  # Delta
                metric_export([good], temporality=0),  # Unspecified
                metric_export([good], temporality=127),  # Unknown future temporality
                metric_export([good], monotonic=False),  # Up-down counter
                metric_export([good], as_gauge=True),
                metric_export([good], scope_extra=field(1, b"")),
                metric_export([good, number_point(1, -1)]),
                metric_export([good, number_point(1, -0.125)]),
                metric_export([good, number_point(1, 1, start=0)]),
            ])
    else:
        invalid += [metric_export([good]), metric_export([number_point(0, 1)] * 2)]
    return invalid

def post(url, data, ctype):
    req = urllib.request.Request(url, data=data, method="POST", headers={"Content-Type": ctype})
    with urllib.request.urlopen(req, timeout=5) as resp:
        return resp.status, resp.read()

def decode(text):
    decoder = json.JSONDecoder()
    values = []
    while text.strip():
        record, end = decoder.raw_decode(text.lstrip())
        values.append(record)
        text = text.lstrip()[end:]
    return values

def grpc(port, data):
    framed = root / "grpc-request.bin"
    framed.write_bytes(bytes(1) + struct.pack(">I", len(data)) + data)
    result = subprocess.run(
        ["/usr/bin/curl", "--silent", "--show-error", "--fail", "--max-time", "5",
         "--http2-prior-knowledge", "-H", "Content-Type: application/grpc",
         "-H", "TE: trailers", "--data-binary", "@" + str(framed), "-D", "-",
         "-o", str(root / "grpc-body.bin"),
         f"http://127.0.0.1:{port}/opentelemetry.proto.collector.metrics.v1.MetricsService/Export"],
        capture_output=True, check=True,
    )
    return result.stdout.lower().splitlines()


def run(binary, mode, native=False):
    label = ("native-" if native else "stock-") + mode
    args = [binary, "--config", str(config), "registry", "live-check", "--v2",
            "--skip-policies", "--input-source", "otlp", "--input-format", "json",
            "--format", "json", "--fail-on", "none", "--otlp-grpc-address", "127.0.0.1",
            "--otlp-grpc-port", "0", "--otlp-http-port", "0", "--admin-port", "0",
            "--inactivity-timeout", "20"]
    if native:
        lane_flag = ("--cue-otlp-cumulative-counter" if counter else
                     "--cue-otlp-numeric-gauge" if numeric else "--cue-otlp-integer-gauge")
        args += [lane_flag, "--cue-skip-live-advice",
                 "--cue-file", str(native_model), "--cue-file", str(publication)]
    else:
        args += ["-r", str(model)]
    out_path, err_path = root / f"{label}.stdout", root / f"{label}.stderr"
    with out_path.open("wb") as out, err_path.open("wb") as err:
        process = subprocess.Popen(args, stdout=out, stderr=err, cwd=root)
        try:
            gp, hp, ap = listener_ports(process, err_path)
            assert ORACLE["admin_json"](ap, "GET", "/health") == {"status": "ready"}
            if native:
                if mode == "http":
                    for data in rejected_requests():
                        ORACLE["request"](hp, "POST", "/v1/metrics", 400, data,
                                          "application/x-protobuf")
                else:
                    for data in rejected_requests():
                        assert b"grpc-status: 3" in grpc(gp, data)
            for data in accepted_requests():
                if mode == "http":
                    status, _ = post(f"http://127.0.0.1:{hp}/v1/metrics", data,
                                     "application/x-protobuf")
                    assert status == 200
                else:
                    assert b"grpc-status: 0" in grpc(gp, data)
            status, _ = post(f"http://127.0.0.1:{ap}/stop", b"", "text/plain")
            assert status == 200
            assert process.wait(12) == 0, err_path.read_text()
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()
    return decode(out_path.read_text())


projection = json.loads(subprocess.check_output(
    [converter, "export", *(str(ROOT / "cue-native" / name) for name in
       ("registry.cue", "materialized.cue", "live-metric-replay.cue", "live-namespace-rule.cue",
        "live-otlp-cumulative-counter.cue" if counter else "live-otlp-integer-gauge.cue")),
     str(native_model), str(publication), "-e",
     "liveOtlpCumulativeCounterRegistry" if counter else "liveOtlpIntegerGaugeRegistry"]
))
assert [m["metric"]["name"] for m in projection["metrics"]] == [name]

stock_frames = run(stock, "http")
assert run(stock, "grpc") == stock_frames
assert len(stock_frames) == 3
if numeric:
    for entry, expected in zip(stock_frames[:2], expected_numeric, strict=True):
        rows = entry["metric"]["data_points"]
        assert len(rows) == len(expected)
        for i, (row, value) in enumerate(zip(rows, expected, strict=True)):
            observed = row["value"]
            assert type(observed) is type(value), (type(observed), type(value))
            if type(value) is float:
                assert struct.pack("<d", observed) == struct.pack("<d", value)
            else:
                assert observed == value
            assert row["end_time"] == f"2025-12-10T20:00:00.{i + 1:09d}+00:00"
            if counter or i == 1:
                assert row["start_time"] == "2025-12-10T20:00:00+00:00"
            else:
                assert "start_time" not in row
    assert stock_frames[2]["total_entities_by_type"] == {"metric": 2, "data_point": 37}
else:
    rows = [entry["metric"]["data_points"][0] for entry in stock_frames[:2]]
    assert [row["value"] for row in rows] == [9007199254740992, 9007199254740993]
    assert [row["end_time"] for row in rows] == [
        "2025-12-10T20:00:00.000000001+00:00", "2025-12-10T20:00:00.000000002+00:00",
    ]
    assert all("start_time" not in row for row in rows)
    assert stock_frames[2]["total_entities_by_type"] == {"metric": 2, "data_point": 2}
if os.environ.get("WEAVER_GAUGE_STOCK_ONLY") != "1":
    for transport in ("http", "grpc"):
        frames = run(candidate, transport, native=True)
        assert frames == stock_frames, (transport, frames, stock_frames)
        if numeric:
            for actual, expected in zip(frames[:2], stock_frames[:2], strict=True):
                for row, oracle in zip(actual["metric"]["data_points"],
                                       expected["metric"]["data_points"], strict=True):
                    value = row["value"]
                    assert type(value) is type(oracle["value"])
                    if type(value) is float:
                        assert struct.pack("<d", value) == struct.pack("<d", oracle["value"])

if counter and os.environ.get("WEAVER_GAUGE_STOCK_ONLY") != "1":
    wrong_model = root / "wrong.cue"
    wrong_model.write_text(native_model.read_text().replace('"counter"', '"gauge"'))
    mismatch = subprocess.run(
        [candidate, "--config", str(config), "registry", "live-check", "--v2",
         "--skip-policies", "--format", "json", "--input-source", "otlp", "--input-format", "json",
         "--cue-otlp-cumulative-counter", "--cue-skip-live-advice",
         "--cue-file", str(wrong_model), "--cue-file", str(publication)],
        capture_output=True, cwd=root, timeout=10,
    )
    assert mismatch.returncode == 1 and not mismatch.stdout, mismatch
    assert b"_liveOtlpCounterSupported" in mismatch.stderr, mismatch.stderr
    assert b"listening" not in mismatch.stderr.lower(), mismatch.stderr
