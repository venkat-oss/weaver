#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Exercise the scoped native illegal-namespace rule on a real OTLP stream."""

import json
import os
from pathlib import Path
import runpy
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parent.parent
ORACLE = runpy.run_path(str(ROOT / "cue-native/test-otlp-http-cli.py"))
FIXTURE = ROOT / "cue-native/testdata/live-advice-namespace"
f = ORACLE["field"]
request = ORACLE["request"]
PROTOBUF = ORACLE["PROTOBUF"]


def attribute(key):
    return f(1, key.encode()) + f(2, f(1, b"x"))


def trace(span_id, name, key, resource=None):
    span = f(1, bytes(range(16))) + f(2, bytes([span_id]) * 8) + f(5, name.encode()) + f(6, 1)
    if key is not None:
        span += f(9, attribute(key))
    context = f(1, f(1, attribute(resource))) if resource else b""
    return f(1, context + f(2, f(2, span)))


def config(path, waived):
    target = path / ("waived.toml" if waived else "matcher.toml")
    exclude = ["extends_namespace", "missing_attribute"]
    if waived:
        exclude.append("illegal_namespace")
    target.write_text((FIXTURE / "matcher.toml").read_text() +
                      "\n[[live-check.finding_filters]]\nexclude = " + json.dumps(exclude) + "\n")
    return target


def argv(binary, settings):
    return [
        binary, "--config", str(settings), "registry", "live-check",
        "--v2", "--skip-policies", "--input-source", "otlp", "--input-format", "json",
        "--format", "json", "--otlp-grpc-port", "0", "--otlp-http-port", "0", "--admin-port", "0",
        "--inactivity-timeout", "30", "--fail-on", "violation",
    ]


def documents(data):
    decoder = json.JSONDecoder()
    remainder = data.strip()
    items = []
    while remainder:
        item, end = decoder.raw_decode(remainder)
        items.append(item)
        remainder = remainder[end:].lstrip()
    return items


cases = [
    ("advise-many", "lab.active.extra"),
    ("advise-clean", "unknown.clean"),
    ("advise-repeat", "lab.active.extra"),
    ("advise-obsolete", "old.value.extra"),
    ("advise-partial", "lab.active"),
    ("advise-empty", None),
]


def run(binary, directory, settings, *, model=None, publication=None, expect_exit, context=False):
    native = model is not None
    out = directory / "out"
    err = directory / "err"
    args = argv(binary, settings)
    if native:
        args += ["--cue-file", str(model), "--cue-file", str(publication), "--cue-otlp-spans",
                 "--cue-illegal-namespace-advice"]
    else:
        args += ["-r", str(FIXTURE / "registry")]
    with out.open("wb") as stdout, err.open("wb") as stderr:
        proc = subprocess.Popen(args, cwd=directory, stdout=stdout, stderr=stderr)
        try:
            _, port, admin = ORACLE["listener_ports"](proc, err)
            if native:
                original = model.read_bytes()
                model.write_bytes(b"not valid CUE")
            try:
                for span_id, (name, key) in enumerate(cases, 1):
                    resource = key if context and span_id == 1 else None
                    payload = trace(span_id, name, key, resource)
                    assert request(port, "POST", "/v1/traces", 200, payload, PROTOBUF) == (PROTOBUF, b"")
                    if span_id == 1:
                        deadline = time.monotonic() + 10
                        while not out.stat().st_size and proc.poll() is None and time.monotonic() < deadline:
                            time.sleep(.02)
                        assert out.stat().st_size, "first frame did not stream before stop"
                assert ORACLE["admin_json"](admin, "POST", "/stop") == {
                    "state": "stopped", "report": False,
                }
                assert proc.wait(timeout=15) == expect_exit
            finally:
                if native:
                    model.write_bytes(original)
        except Exception as exc:
            raise AssertionError(err.read_text(errors="replace")) from exc
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=5)
    return documents(out.read_text())


def illegal(row):
    return [finding for finding in row["live_check_result"]["all_advice"]
            if finding["id"] == "illegal_namespace"]


def extract(items):
    spans = [v["span"] for v in items[:-1] if "span" in v]
    assert [s["name"] for s in spans] == [n for n, _ in cases]
    by_span = [[finding for attr in span["attributes"] for finding in illegal(attr)]
               for span in spans]
    assert all(f["signal_type"] == "span" and f["signal_name"] == span["name"]
               for span, findings in zip(spans, by_span) for f in findings)
    expected_stats = items[-1]["advice_type_counts"].get("illegal_namespace", 0)
    assert expected_stats == sum(map(len, by_span))
    return by_span


def main():
    stock = ORACLE["executable"]("WEAVER", "weaver")
    candidate = ORACLE["executable"]("WEAVER_CLI", str(ROOT / "target/debug/weaver"))
    assert subprocess.check_output([stock, "--version"], text=True).strip() == "weaver 0.29.0"
    with tempfile.TemporaryDirectory(prefix="cue-otlp-advice-") as folder:
        path = Path(folder)
        enabled = config(path, False)
        waived = config(path, True)
        expected = extract(run(stock, path, enabled, expect_exit=1))
        assert [[f["context"]["namespace"] for f in row] for row in expected] == [
            ["lab", "lab.active"], [], ["lab", "lab.active"], [], ["lab"], [],
        ], expected
        assert extract(run(stock, path, waived, expect_exit=0)) == [[], [], [], [], [], []]
        if os.environ.get("WEAVER_OTLP_ADVICE_STOCK_ONLY") == "1":
            return
        publication = path / "publication.cue"
        publication.write_text('package registry\npublication: schema_url: "https://test.example/advice/1.0.0"\n')
        cue = os.environ.get("CUE", "cue")
        published = path / "registry.json"
        published.write_bytes(subprocess.check_output([
            cue, "export", str(ROOT / "cue-native/registry.cue"), str(ROOT / "cue-native/import-v2.cue"),
            str(FIXTURE / "registry/model.yaml"), "-l", "source:", "-e", "registry",
        ]))
        model = path / "registry.cue"
        subprocess.run([cue, "import", "-p", "registry", "-l", "registry:", str(published),
                        "-o", str(model)], check=True)
        native = run(candidate, path, enabled, model=model, publication=publication, expect_exit=1, context=True)
        assert extract(native) == expected
        resource, = [doc["resource"] for doc in native if "resource" in doc]
        assert resource["attributes"][0]["name"] == "lab.active.extra"
        assert not illegal(resource["attributes"][0]), resource
        assert extract(run(candidate, path, waived, model=model, publication=publication, expect_exit=0)) == [[], [], [], [], [], []]
        base = argv(candidate, enabled) + ["--cue-file", str(model), "--cue-file", str(publication), "--cue-otlp-spans", "--diagnostic-format", "json"]
        forged = path / "forged.cue"
        forged.write_text('package registry\n_liveAdviceAttributeKeys: "lab.forged": true\n')
        for extra, status, diagnostic in (
            ([], 1, b"explicit CUE advice"),
            (["--cue-invalid-attribute-format-advice"], 1, b"CUE OTLP spans support only"),
            (["--cue-namespace-shape-advice"], 1, b"CUE OTLP spans support only"),
            (["--cue-illegal-namespace-advice", "--cue-file", str(forged)], 1, b"lab.forged"),
            (["--cue-illegal-namespace-advice", "--cue-skip-live-advice"], 2, b"cannot be used with"),
        ):
            result = subprocess.run(base + extra, cwd=path, capture_output=True, timeout=15)
            assert result.returncode == status and diagnostic in result.stderr, result
            assert b"listener started on" not in result.stderr and not result.stdout, result
    print("Scoped CUE OTLP illegal-namespace findings match pinned stock span occurrences and filters.")


if __name__ == "__main__":
    main()
