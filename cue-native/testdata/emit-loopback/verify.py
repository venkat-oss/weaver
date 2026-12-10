#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Exercise stock/native registry emit against a local Weaver OTLP receiver."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time
from urllib.request import ProxyHandler, Request, build_opener

repo = Path(sys.argv[1]).resolve()
stock = os.environ.get("WEAVER", "weaver")
native = os.environ.get("WEAVER_CLI", "target/debug/weaver")
cue = os.environ.get("CUE", "cue")
env = {
    key: val for key, val in os.environ.items()
    if not key.startswith("OTEL_")
}
env.update(OTEL_TRACES_SAMPLER="always_off", NO_PROXY="127.0.0.1", no_proxy="127.0.0.1")
opener = build_opener(ProxyHandler({}))
url = "https://example.test/emit/1.0.0"

def run(args, **kwargs):
    return subprocess.run(args, cwd=repo, env=env, check=True, timeout=20, **kwargs)

def admin(base, path, post=False):
    with opener.open(Request(base + path, method="POST" if post else "GET"), timeout=5) as response:
        return json.load(response)

def emit_case(root, config, source, name, emitter, source_flags, expect_failure=False):
    server_log = root / (name + ".receiver.log")
    server_args = [
        native, "--config", config, "registry", "live-check", "-r", source, "--v2",
        "--skip-policies", "--format", "json", "--no-stream", "--output", "http",
        "--fail-on", "none", "--otlp-grpc-address", "127.0.0.1", "--otlp-grpc-port", "0",
        "--otlp-http-port", "0", "--admin-port", "0", "--inactivity-timeout", "0",
    ]
    with server_log.open("wb") as capture:
        receiver = subprocess.Popen(server_args, cwd=repo, env=env, stdout=capture, stderr=subprocess.STDOUT)
        try:
            deadline = time.monotonic() + 15
            while True:
                log = server_log.read_text(encoding="utf-8", errors="replace")
                grpc = re.search(r"OTLP gRPC listener started on (127\.0\.0\.1:[0-9]+)", log)
                api = re.search(r"POST to (http://127\.0\.0\.1:[0-9]+)/stop", log)
                if grpc and api:
                    break
                if receiver.poll() is not None or time.monotonic() >= deadline:
                    raise AssertionError("OTLP receiver never became ready:\n" + log)
                time.sleep(0.05)
            base = api.group(1)
            assert admin(base, "/health") == {"status": "ready"}
            emission = subprocess.run([
                emitter, "--quiet", "--config", config, "registry", "emit", "--v2",
                "--skip-policies", "--endpoint", "http://" + grpc.group(1),
                *source_flags,
            ], cwd=repo, env=env, timeout=20, capture_output=True, text=True)
            if expect_failure:
                assert emission.returncode != 0 and "lab.absent" in emission.stderr, emission
            else:
                assert emission.returncode == 0, emission
            assert admin(base, "/stop", post=True) == {"state": "stopped", "report": True}
            result = admin(base, "/report")
            assert admin(base, "/shutdown", post=True) == {"state": "shutting_down"}
            assert receiver.wait(timeout=5) == 0, server_log.read_text()
            return result
        finally:
            if receiver.poll() is None:
                receiver.kill()
                receiver.wait(timeout=3)

with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    config = root / "weaver.toml"
    config.write_text("")
    source = root / "source"
    source.mkdir()
    (source / "manifest.yaml").write_text(
        f"file_format: definition_manifest/2.0\nschema_url: {url}\nstability: stable\n")
    model = source / "model.yaml"
    model.write_text("""file_format: definition/2
attributes:
  - key: lab.code
    type: int
    stability: stable
    brief: Exact integer.
    examples: [42]
events:
  - name: lab.received
    brief: Sample event.
    stability: stable
    requirement_level: opt_in
    attributes:
      - ref: lab.code
        requirement_level: recommended
        examples: [9007199254740993, 7]
event_refinements:
  - id: lab.received.refinement
    ref: lab.received
    attributes:
      - ref: lab.code
        examples: [11]
""")
    authored = root / "model.json"
    with authored.open("wb") as output:
        run([cue, "export", "cue-native/registry.cue", "cue-native/import-v2.cue",
             model, "-l", "source:", "-e", "registry"], stdout=output)
    cue_file = root / "model.cue"
    run([cue, "import", "-p", "registry", "-l", "registry:", authored, "-o", cue_file])
    with cue_file.open("a") as output:
        output.write(f'\npublication: schema_url: "{url}"\n')
    expected = emit_case(root, config, source, "stock", stock, ["-r", source])
    observed = emit_case(root, config, source, "native", native, ["--cue-file", cue_file])
    invalid_cue_file = root / "missing.cue"
    invalid_cue_file.write_text(
        'package registry\nregistry: events: "lab.received": attributes: "lab.absent": requirement_level: "required"\n')
    rejected = emit_case(
        root, config, source, "native-invalid", native,
        ["--cue-file", cue_file, "--cue-file", invalid_cue_file], expect_failure=True)

    def log_payload(report):
        sample, = [item["log"] for item in report["samples"] if "log" in item]
        assert "timestamp" in sample, sample
        assert not any("span" in item or "metric" in item for item in report["samples"])
        scope, = [item["instrumentation_scope"] for item in report["samples"]
                  if "instrumentation_scope" in item]
        return {
            "scope": scope["name"],
            **{key: sample[key] for key in ("event_name", "severity_number", "severity_text", "body")},
            "attributes": [(a["name"], a["type"], a["value"]) for a in sample["attributes"]],
        }

    assert log_payload(observed) == log_payload(expected) == {
        "scope": "weaver", "event_name": "lab.received", "body": "lab.received",
        "severity_text": "INFO", "severity_number": 9,
        "attributes": [("lab.code", "int", 9007199254740993)],
    }
    assert rejected["samples"] == [], rejected
    print("Verified stock/native OTLP gRPC event parity and empty capture on native validation failure.")
