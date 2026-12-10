# SPDX-License-Identifier: Apache-2.0
"""Compare complete bounded integer-gauge streams over real loopback transports."""
import json, os, struct, subprocess, tempfile, urllib.error, urllib.request, runpy
from pathlib import Path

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
(model / "model.yaml").write_text("file_format: definition/2\nmetrics:\n  - name: lab.gauge\n    instrument: gauge\n    unit: '1'\n    stability: stable\n    brief: Exact gauge.\n    requirement_level: recommended\n")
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

def request(i, end=None, extra=b""):
    if end is None:
        end = 1765396800000000001 + i
    point = ((fixed(2, 0) if i == 0 else b"") + fixed(3, end)
             + fixed(6, 9007199254740992 + i) + extra)
    metric = field(1, b"lab.gauge") + field(3, b"1") + field(5, field(1, point))
    return field(1, field(2, field(2, metric)))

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
        args += ["--cue-otlp-integer-gauge", "--cue-skip-live-advice",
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
                # Reject unsupported shapes before enqueue, including timestamps
                # the converter would silently omit and exemplar-bearing points.
                invalid = (b"", request(0) + request(1),
                           request(0, end=1 << 63), request(0, extra=field(5, b"")))
                if mode == "http":
                    for data in invalid:
                        ORACLE["request"](hp, "POST", "/v1/metrics", 400, data,
                                          "application/x-protobuf")
                else:
                    for data in invalid:
                        assert b"grpc-status: 3" in grpc(gp, data)
            for i in range(2):
                data = request(i)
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
        "live-otlp-integer-gauge.cue")),
     str(native_model), str(publication), "-e", "liveOtlpIntegerGaugeRegistry"]
))
assert [m["metric"]["name"] for m in projection["metrics"]] == ["lab.gauge"]

stock_frames = run(stock, "http")
assert run(stock, "grpc") == stock_frames
assert len(stock_frames) == 3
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
