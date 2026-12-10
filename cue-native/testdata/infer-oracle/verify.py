#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Compare stock and CUE inference using deterministic loopback OTLP/HTTP protobuf."""
import json
import os
from pathlib import Path
import re
import struct
import subprocess
import sys
import tempfile
import time
from urllib.request import ProxyHandler, Request, build_opener

repo = Path(sys.argv[1]).resolve()
stock = os.environ.get("WEAVER", "weaver")
native = os.environ.get("WEAVER_CLI", "target/debug/weaver")
cue = os.environ.get("CUE", "cue")
opener = build_opener(ProxyHandler({}))


def varint(number):
    data = bytearray()
    number &= (1 << 64) - 1
    while number > 127:
        data.append((number & 127) | 128)
        number >>= 7
    data.append(number)
    return bytes(data)


def field(tag, value):
    if isinstance(value, int):
        return varint(tag << 3) + varint(value)
    if isinstance(value, str):
        value = value.encode()
    return varint((tag << 3) | 2) + varint(len(value)) + value


def attribute(key, value):
    if isinstance(value, list):
        wire = field(5, b"".join(field(1, field(3, item)) for item in value))
    elif isinstance(value, int):
        wire = field(3, value)
    else:
        wire = field(1, value)
    return field(1, key) + field(2, wire)


def batch(records, resource=None):
    # Resource{Logs,Metrics,Spans}.scope_* and Scope*.items are all field 2.
    scope = field(1, field(1, "lab.instrumentation")) + b"".join(field(2, row) for row in records)
    return field(1, (field(1, resource) if resource is not None else b"") + field(2, scope))


def logs(conflict=False):
    examples = [9007199254740992, 9007199254740993, 2, 2, 3, 4, 5, "type-drift"]
    event = field(12, "lab.observed")
    records = [event + field(6, attribute("lab.seq", example)) for example in examples]
    records.insert(0, event + field(6, attribute("lab.codes", [7, 9])))
    records.append(field(6, attribute("lab.no_name", "ignored")))
    if conflict:
        records.append(event + field(6, attribute("lab.codes", 7)))
    return batch(records, field(1, attribute("lab.site", "west")))


def traces():
    event = field(2, "lab.observed") + field(3, attribute("lab.from_span_event", "joined"))
    span = (field(5, "lab.request") + field(6, 2)
            + field(9, attribute("lab.region", "us")) + field(11, event))
    same_name_other_kind = field(5, "lab.request") + field(6, 3)
    return batch([span, same_name_other_kind])


def metrics(unit):
    point = field(7, attribute("lab.fleet", "primary")) + varint((6 << 3) | 1) + struct.pack("<q", 9)
    metric = field(1, "lab.duration") + field(3, unit) + field(5, field(1, point))
    changed = field(1, "lab.duration") + field(3, "ms") + field(7, field(3, 1))
    unsupported_summary = field(1, "lab.summary") + field(11, b"")
    return batch([metric, changed, unsupported_summary])


def request(url, path, payload=None):
    data = payload
    headers = {"Content-Type": "application/x-protobuf"} if payload is not None else {}
    if path == "/stop":
        data = b""
    with opener.open(Request(url + path, data=data, headers=headers), timeout=6) as response:
        return response.read()


def infer(root, binary, identity, *, use_cue=False, send=True, unit="s", conflict=False, failure=None):
    config = root / "config.toml"
    config.write_text("")
    output = root / (identity + "-out")
    log = root / (identity + ".log")
    args = [binary, "--config", str(config), "registry", "infer", "-o", str(output),
            "--otlp-grpc-address", "127.0.0.1", "--otlp-grpc-port", "0", "--otlp-http-port", "0",
            "--admin-port", "0", "--inactivity-timeout", "0"]
    if use_cue:
        args.extend(["--format", "cue"])
    with log.open("wb") as capture:
        receiver = subprocess.Popen(args, cwd=repo, stdout=capture, stderr=subprocess.STDOUT)
        try:
            deadline = time.monotonic() + 10
            while True:
                content = log.read_text(encoding="utf-8", errors="replace")
                http = re.search(r"HTTP server on (127\.0\.0\.1:[0-9]+)", content)
                api = re.search(r"POST to (http://127\.0\.0\.1:[0-9]+)/stop", content)
                if http and api:
                    break
                if receiver.poll() is not None or time.monotonic() >= deadline:
                    raise AssertionError(content)
                time.sleep(0.05)
            assert json.loads(request(api.group(1), "/health")) == {"status": "ready"}
            if send:
                base = "http://" + http.group(1)
                for path, payload in (("/v1/logs", logs(conflict)), ("/v1/traces", traces()), ("/v1/metrics", metrics(unit))):
                    request(base, path, payload)
            assert json.loads(request(api.group(1), "/stop"))["state"] == "stopped"
            exit_code = receiver.wait(timeout=8)
            if failure is not None:
                text = log.read_text()
                assert exit_code != 0 and failure in text, text
                return None
            assert exit_code == 0, log.read_text()
            if not send:
                assert not output.exists(), str(output)
                return None
            return (output / ("registry.inferred.cue" if use_cue else "registry.yaml")).read_bytes()
        finally:
            if receiver.poll() is None:
                receiver.kill()
                receiver.wait(timeout=3)


def export(path, *args):
    return json.loads(subprocess.check_output([cue, "export", path, *args], cwd=repo, text=True, timeout=10))


with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    first = infer(root, stock, "stock")
    assert first == infer(root, stock, "stock-repeat")
    infer(root, stock, "stock-empty", send=False)
    infer(root, native, "native-yaml")
    infer(root, native, "native-cue", use_cue=True)
    infer(root, native, "native-empty", use_cue=True, send=False)
    doc = export(root / "stock-out/registry.yaml")
    assert export(root / "native-yaml-out/registry.yaml") == doc
    artifact = root / "native-cue-out/registry.inferred.cue"
    proposal = export(artifact, "-e", "inference")
    assert proposal == {"format": "weaver.cue/inferred/1", "definition": doc}
    subprocess.run([cue, "vet", "-c", artifact], cwd=repo, check=True, timeout=10)
    assert sorted(path.name for path in artifact.parent.iterdir()) == ["registry.inferred.cue"]

    # Blank observed units stay blank rather than being populated with guesses.
    infer(root, native, "native-blank", use_cue=True, unit="")
    blank = export(root / "native-blank-out/registry.inferred.cue", "-e", "inference.definition")
    assert blank["metrics"][0]["unit"] == ""
    blank["metrics"][0]["unit"] = "s"
    assert blank == doc

    # The stock accumulator can attach a later scalar example to an array type.
    # CUE mode must not silently discard it or publish an ill-typed proposal.
    infer(root, stock, "stock-conflict", conflict=True)
    conflict = export(root / "stock-conflict-out/registry.yaml")
    array = next(item for item in conflict["attributes"] if item["key"] == "lab.codes")
    assert array["type"] == "int[]" and array["examples"] == 7, array
    infer(root, native, "native-conflict", use_cue=True, conflict=True,
          failure="inferred proposal rejected")
    assert not (root / "native-conflict-out").exists()

    # Use the same path again and confirm the original complete artifact survives.
    original = artifact.read_bytes()
    infer(root, native, "native-cue", use_cue=True, unit="ms", failure="could not publish inferred proposal")
    assert artifact.read_bytes() == original
    assert sorted(path.name for path in artifact.parent.iterdir()) == ["registry.inferred.cue"]

    assert doc["file_format"] == "definition/2"
    assert [a["key"] for a in doc["attributes"]] == [
        "lab.codes", "lab.fleet", "lab.from_span_event", "lab.region", "lab.seq", "lab.site",
    ]
    attrs = {a["key"]: a for a in doc["attributes"]}
    assert attrs["lab.codes"]["type"] == "int[]" and "examples" not in attrs["lab.codes"]
    assert attrs["lab.seq"]["type"] == "int"
    assert attrs["lab.seq"]["examples"] == [9007199254740992, 9007199254740993, 2, 3, 4]
    assert attrs["lab.site"]["examples"] == "west"
    event, = doc["events"]
    assert event["name"] == "lab.observed"
    assert event["attributes"] == [{"ref": x} for x in ("lab.codes", "lab.from_span_event", "lab.seq")]
    span, = doc["spans"]
    assert (span["type"], span["kind"], span["name"]) == ("lab.request", "server", {"note": "lab.request"})
    metric, = doc["metrics"]
    assert (metric["name"], metric["instrument"], metric["unit"]) == ("lab.duration", "gauge", "s")
    assert metric["attributes"] == [{"ref": "lab.fleet"}]
    for signal in [*doc["spans"], *doc["events"], *doc["metrics"]]:
        assert signal["brief"] == "" and signal["stability"] == "development"
        assert "requirement_level" not in signal
    print("Verified stock/CUE inference parity, no-clobber, and conflicting-example refusal.")
