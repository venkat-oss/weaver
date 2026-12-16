# SPDX-License-Identifier: Apache-2.0
"""Unqualified manual listener tests. Never included by default."""

load(":scenario.bzl", "scenario")

_HTTP = ["test-otlp-http-cli.py"]
_LIVE_CHECK = ["testdata/live-check-oracle/" + path for path in [
    "matcher.toml",
    "registry/manifest.yaml",
    "registry/model.yaml",
]]
_LIVE_ADVICE = ["testdata/live-advice-namespace/" + path for path in [
    "matcher.toml",
    "registry/manifest.yaml",
    "registry/model.yaml",
]]
_IMPORT = ["registry.cue", "import-v2.cue"]
_ADVICE = _HTTP + _LIVE_ADVICE + _IMPORT + ["test-cue-otlp-advice-cli.py"]
_SPAN = _HTTP + _LIVE_CHECK + _IMPORT + ["test-cue-otlp-span-cli.py"]
_GAUGE = _HTTP + _IMPORT + [
    "test-cue-otlp-gauge-cli.py",
    "live-metric-replay.cue",
    "live-namespace-rule.cue",
    "materialized.cue",
]
_ORDINARY_GAUGE = _GAUGE + ["live-otlp-integer-gauge.cue"]
_SERVE = [
    "testdata/events/model.yaml",
    "testdata/events/registry.cue",
    "testdata/package-policy/policy.cue",
    "testdata/package-policy/registry.cue",
    "testdata/package-policy/violations.cue",
] + ["testdata/serve-oracle/" + path for path in [
    "entities.cue",
    "entities.yaml",
    "metrics.cue",
    "metrics.yaml",
    "spans.cue",
    "spans.yaml",
    "verify.py",
]]

_RECIPES = [
    ("cue-otlp-advice-cli", "-", _ADVICE),
    ("cue-otlp-context-cli", "-", _SPAN + ["test-cue-otlp-context-cli.py"]),
    ("cue-otlp-cumulative-counter-cli", "absolute", _GAUGE + ["live-otlp-cumulative-counter.cue"]),
    ("cue-otlp-format-advice-cli", "-", _ADVICE + ["test-cue-otlp-format-advice-cli.py"]),
    ("cue-otlp-gauge-cli", "absolute", _ORDINARY_GAUGE),
    ("cue-otlp-numeric-gauge-cli", "absolute", _ORDINARY_GAUGE),
    ("cue-otlp-span-cli", "-", _SPAN + ["testdata/live-check-oracle/otlp-trace-report.json"]),
    ("emit-loopback", "-", ["testdata/emit-loopback/verify.py"]),
    ("infer-cli", "-", ["testdata/infer-oracle/verify.py"]),
    ("otlp-http-cli", "path", _HTTP + _LIVE_CHECK + ["testdata/live-check-oracle/otlp-trace-report.json"]),
    ("serve-cli", "-", _SERVE),
]

def loopback_tests():
    tests = []
    for slug, curl, fixtures in _RECIPES:
        name = slug.replace("-", "_") + "_test"
        scenario(
            name = name,
            script = "//cue-native:test-" + slug + ".sh",
            fixtures = ["//cue-native:" + path for path in fixtures],
            parity = True,
            isolated_loopback = curl,
            exclusive_cue = slug == "serve-cli",
        )
        tests.append(":" + name)
    native.test_suite(name = "isolated_loopback_regressions", tests = tests, tags = ["manual"])
