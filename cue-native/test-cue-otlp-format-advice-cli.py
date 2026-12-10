#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Qualify scoped attribute-format advice on real OTLP spans."""
import json
import os
from pathlib import Path
import runpy
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent.parent
BASE = runpy.run_path(str(ROOT / "cue-native/test-cue-otlp-advice-cli.py"))
ORACLE = BASE["ORACLE"]
FIXTURE = BASE["FIXTURE"]
FRAMES = [
    ("advise-both", "lab.active.Bad"),
    ("advise-clean", "unknown.year_2025"),
    ("advise-newline", "unknown.end\n"),
    ("advise-unicode", "unknown.é"),
    ("advise-repeat", "lab.active.Bad"),
    ("advise-empty", None),
]
FORMAT = "--cue-invalid-attribute-format-advice"
NAMESPACE = "--cue-illegal-namespace-advice"


def configuration(path, label, *, format_rule=True, namespace=False):
    result = path / f"{label}.toml"
    excluded = ["extends_namespace", "missing_namespace", "missing_attribute"]
    if not format_rule:
        excluded.append("invalid_format")
    if not namespace:
        excluded.append("illegal_namespace")
    result.write_text((FIXTURE / "matcher.toml").read_text() +
                      "\n[[live-check.finding_filters]]\nexclude = " + json.dumps(excluded) + "\n")
    return result


def evidence(items):
    spans = [row["span"] for row in items[:-1] if "span" in row]
    assert [span["name"] for span in spans] == [name for name, _ in FRAMES]
    results = []
    for span, (_, key) in zip(spans, FRAMES):
        assert [attr["name"] for attr in span["attributes"]] == ([] if key is None else [key])
        findings = [finding for a in span["attributes"] for finding in a["live_check_result"]["all_advice"]]
        assert all(f["signal_type"] == "span" and f["signal_name"] == span["name"] for f in findings)
        results.append(sorted(findings, key=lambda f: (f["id"], json.dumps(f["context"], sort_keys=True))))
    return results, items[-1]


def main():
    stock = ORACLE["executable"]("WEAVER", "weaver")
    candidate = ORACLE["executable"]("WEAVER_CLI", str(ROOT / "target/debug/weaver"))
    assert subprocess.check_output([stock, "--version"], text=True).strip() == "weaver 0.29.0"
    with tempfile.TemporaryDirectory(prefix="cue-otlp-format-advice-") as folder:
        path = Path(folder)
        matrix = [
            (configuration(path, "format"), (FORMAT,), 1),
            (configuration(path, "both", namespace=True), (NAMESPACE, FORMAT), 1),
            (configuration(path, "waived", format_rule=False), (FORMAT,), 0),
        ]
        run = BASE["run"]
        expected = [evidence(run(stock, path, config, expect_exit=status, frames=FRAMES))
                    for config, _, status in matrix]
        assert [[f["id"] for f in row] for row in expected[0][0]] == [
            ["invalid_format"], [], ["invalid_format"], ["invalid_format"], ["invalid_format"], [],
        ]
        assert [[f["id"] for f in row] for row in expected[1][0]] == [
            ["illegal_namespace", "illegal_namespace", "invalid_format"], [],
            ["invalid_format"], ["invalid_format"], ["illegal_namespace", "illegal_namespace", "invalid_format"], [],
        ]
        assert expected[2][0] == [[], [], [], [], [], []]
        if os.environ.get("WEAVER_OTLP_FORMAT_ADVICE_STOCK_ONLY") == "1":
            return
        publication = path / "publication.cue"
        publication.write_text('package registry\npublication: schema_url: "https://test.example/advice/1.0.0"\n')
        cue = os.environ.get("CUE", "cue")
        encoded = path / "registry.json"
        encoded.write_bytes(subprocess.check_output([
            cue, "export", str(ROOT / "cue-native/registry.cue"), str(ROOT / "cue-native/import-v2.cue"),
            str(FIXTURE / "registry/model.yaml"), "-l", "source:", "-e", "registry",
        ]))
        model = path / "registry.cue"
        subprocess.run([cue, "import", "-p", "registry", "-l", "registry:", str(encoded),
                        "-o", str(model)], check=True)
        for (config, rules, status), oracle in zip(matrix, expected):
            report = run(candidate, path, config, model=model, publication=publication,
                         expect_exit=status, frames=FRAMES, rules=rules)
            assert evidence(report) == oracle
        with_resource = run(candidate, path, matrix[0][0], model=model, publication=publication,
                            expect_exit=1, frames=FRAMES, rules=(FORMAT,), context=True)
        resource, = [row["resource"] for row in with_resource if "resource" in row]
        assert resource["attributes"][0]["name"] == FRAMES[0][1]
        assert not any(f["id"] == "invalid_format"
                       for attr in resource["attributes"] for f in attr["live_check_result"]["all_advice"])
        assert evidence(with_resource)[0] == expected[0][0]
        assert with_resource[-1]["advice_type_counts"].get("invalid_format") == 4
        base = BASE["argv"](candidate, matrix[0][0]) + [
            "--cue-file", str(model), "--cue-file", str(publication), "--cue-otlp-spans",
            "--diagnostic-format", "json", FORMAT,
        ]
        template = path / "template.cue"
        template.write_text(
            'package registry\nregistry: attributes: "lab.dynamic": {'
            'type: "template[string]", stability: "stable", brief: "Unqualified template."}\n'
        )
        for extra, status, marker in [
            (["--cue-file", str(template)], 1, b"_liveCheckLocalScalarSpansOnly"),
            (["--cue-namespace-shape-advice"], 1, b"CUE OTLP spans do not support"),
            (["--cue-skip-live-advice"], 2, b"cannot be used with"),
        ]:
            result = subprocess.run(base + extra, cwd=path, capture_output=True, timeout=15)
            assert result.returncode == status and marker in result.stderr, result
            assert b"listener started on" not in result.stderr and not result.stdout, result
    print("Native loopback OTLP format advice matches pinned stock, independently and combined.")


if __name__ == "__main__":
    main()
