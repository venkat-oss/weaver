#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Exact loopback parity for bounded OTLP resource and schema-only scope context."""

from pathlib import Path
import runpy
import subprocess
import sys
import tempfile

helpers = runpy.run_path(str(Path(__file__).with_name("test-cue-otlp-span-cli.py")))
f = helpers["field"]
URL = b"https://example.test/scope/v1"


def attribute(key, value):
    return f(1, key) + f(2, value)


def export(span_id, *, resource=b"", scope=b"", span_extra=b""):
    span = (
        f(1, bytes(range(16))) + f(2, bytes([span_id]) * 8)
        + f(5, b"checkout-http") + f(6, 1)
        + f(9, attribute(b"demo.checkout.id", f(3, helpers["ORACLE"]["INT64"])))
        + span_extra
    )
    return f(1, resource + f(2, f(2, span) + scope))


def run(path, binary, model, publication, *, native=False, grpc=False):
    label = "native" if native else "stock"
    out = path / f"{label}.out"
    err = path / f"{label}.err"
    request = helpers["request"]
    proto = helpers["PROTOBUF"]
    scalar = f(1, attribute(b"service.name", f(1, b"scope-probe")))
    with out.open("wb") as stdout, err.open("wb") as stderr:
        proc = subprocess.Popen(helpers["argv"](binary, native, model, publication),
                                cwd=path, stdout=stdout, stderr=stderr)
        try:
            grpc_port, http_port, admin = helpers["listener_ports"](proc, err)
            if native:
                for unsupported in (
                    export(3, resource=f(3, b"resource-schema")),
                    export(3, resource=f(1, f(2, 1))),  # dropped resource attribute
                    export(3, resource=f(1, f(3, b""))),  # resource entity reference
                    export(3, resource=f(1, scalar * 2)),  # duplicate key
                    export(3, resource=f(1, f(1, attribute(b"array", f(5, b""))))),
                    export(3, resource=f(1, b"".join(
                        f(1, attribute(f"key.{i}".encode(), f(3, i))) for i in range(32)
                    ))),  # 32 resource attributes plus one span attribute
                    export(3, scope=f(1, b"")),  # explicit but empty scope object
                    export(3, scope=f(3, b"X" * 4097)),
                ):
                    request(http_port, "POST", "/v1/traces", 400, unsupported, proto)
            for wire in (
                export(1, resource=f(1, scalar), scope=f(3, URL)),
                export(2),
            ):
                if grpc:
                    helpers["ORACLE"]["grpc_export"](grpc_port, wire, 0)
                else:
                    assert request(http_port, "POST", "/v1/traces", 200, wire, proto) == (
                        proto, b"",
                    )
            assert helpers["admin_json"](admin, "POST", "/stop") == {
                "state": "stopped", "report": False,
            }
            assert proc.wait(timeout=15) == 1
        except Exception as exc:
            raise AssertionError(f"{label}: {exc}\n{err.read_text(errors='replace')}") from exc
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=5)
    return list(helpers["documents"](out.read_text()))


def main():
    args = sys.argv[1:]
    assert args in ([], ["--grpc"], ["--stock-only"]), args
    stock = helpers["stock"]
    assert subprocess.check_output([stock, "--version"], text=True).strip() == "weaver 0.29.0"
    with tempfile.TemporaryDirectory(prefix="cue-otlp-context-") as directory:
        path = Path(directory)
        model = helpers["cue_model"](path)
        publication = path / "publication.cue"
        publication.write_text(
            'package registry\npublication: schema_url: "https://test.example/live-check/1.0.0"\n'
        )
        expected = run(path, stock, model, publication, grpc=args == ["--grpc"])
        resource, scope, first, second, stats = expected
        assert resource["resource"]["attributes"][0]["value"] == "scope-probe"
        assert scope["instrumentation_scope"]["schema_url"] == URL.decode()
        assert scope["instrumentation_scope"]["name"] == ""
        assert [first["span"]["span_id"], second["span"]["span_id"]] == [
            "0101010101010101", "0202020202020202",
        ]
        assert first["span"]["name"] == second["span"]["name"]
        for obs in (first, second):
            value = obs["span"]["attributes"][0]["value"]
            assert type(value) is int and value == helpers["ORACLE"]["INT64"]
        assert stats["total_entities_by_type"] == {
            "resource": 1, "instrumentation_scope": 1, "span": 2, "attribute": 3,
        }
        if args != ["--stock-only"]:
            actual = run(path, helpers["candidate"], model, publication,
                         native=True, grpc=args == ["--grpc"])
            assert actual == expected, actual
    print("Ordered loopback OTLP resource, schema-only scope, two spans and statistics match.")


if __name__ == "__main__":
    main()
