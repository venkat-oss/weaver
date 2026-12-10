#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Optional native gRPC check on a real loopback h2 connection."""

import json
from pathlib import Path
import runpy
import struct
import subprocess
import tempfile


def main():
    helpers = runpy.run_path(str(Path(__file__).resolve().with_name("test-cue-otlp-span-cli.py")))
    with tempfile.TemporaryDirectory(prefix="cue-otlp-grpc-") as tmp:
        root = Path(tmp)
        model = helpers["cue_model"](root)
        publication = root / "publication.cue"
        publication.write_text(
            'package registry\npublication: schema_url: "https://test.example/live-check/1.0.0"\n'
        )
        out = root / "stdout"
        err = root / "stderr"
        args = helpers["argv"](helpers["candidate"], True, model, publication)
        with out.open("wb") as stdout, err.open("wb") as stderr:
            proc = subprocess.Popen(args, cwd=root, stdout=stdout, stderr=stderr)
            try:
                grpc, _, admin = helpers["listener_ports"](proc, err)
                helpers["ORACLE"]["grpc_export"](grpc, helpers["trace_request"](), 0)
                command = [
                    "curl", "--disable", "--noproxy", "*", "--silent", "--show-error",
                    "--http2-prior-knowledge", "--include", "--max-time", "10",
                    "-H", "Content-Type: application/grpc", "-H", "TE: trailers",
                    "--data-binary", "@-",
                    f"http://127.0.0.1:{grpc}/opentelemetry.proto.collector.trace.v1.TraceService/Export",
                ]
                denied = subprocess.run(
                    command, input=struct.pack(">BI", 0, 0), capture_output=True,
                    check=True, timeout=15,
                ).stdout
                assert b"grpc-status: 3\r\n" in denied and b"exactly%20one%20span" in denied, denied
                assert helpers["admin_json"](admin, "POST", "/stop") == {
                    "state": "stopped", "report": False,
                }
                assert proc.wait(timeout=15) == 1
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait(timeout=5)
        actual = list(helpers["documents"](out.read_text()))
        expected = json.loads((helpers["FIXTURE"] / "otlp-trace-report.json").read_text())
        assert actual == expected["samples"] + [expected["statistics"]], actual
    print("Native gRPC full typed report and status-3 rejection match scoped expectations.")


if __name__ == "__main__":
    main()
