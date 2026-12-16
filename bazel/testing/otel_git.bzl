# SPDX-License-Identifier: Apache-2.0
"""Archived OTel Markdown fixtures with the authentic Packages revision."""

load(":scenario.bzl", "scenario")

_MARKDOWN = ["markdown-links.cue", "materialized.cue", "metric-markdown.cue", "registry-markdown.cue", "registry.cue"]
_EVENTS = ["otel-event-markdown.cue", "otel-span-markdown.cue"]
_SNIPPETS = _MARKDOWN + _EVENTS + [
    "import-v2.cue",
    "otel-entity-markdown.cue",
    "otel-entity-snippets.cue",
    "otel-metric-markdown.cue",
    "otel-signal-snippets.cue",
    "otel-span-snippets.cue",
]
_PAGES = ["otel-attribute-pages.cue", "otel-signals-markdown.cue"]
_SCENARIOS = {
    "otel-association-tree": _SNIPPETS + _PAGES + [
        "qualify-otel-association-tree.sh",
        "read-association-provider.cue",
        "read-association-provider.sh",
        "testdata/package/cli-parity.cue",
    ],
    "otel-deprecated-event-snippets": _MARKDOWN + _EVENTS + ["import-v2.cue", "testdata/otel-deprecated-event-snippets/model.yaml"],
    "otel-footnotes-snippets": _SNIPPETS,
    "otel-snippets-fixture": _SNIPPETS + _PAGES,
}

def otel_git_tests():
    names = []
    for slug, fixtures in _SCENARIOS.items():
        name = slug.replace("-", "_") + "_test"
        scenario(
            name = name,
            script = "//cue-native:test-" + slug + ".sh",
            fixtures = ["//cue-native:" + fixture for fixture in fixtures],
            git_archive = "@weaver_packages//:archive",
            git_commit = ":packages.commit.b64",
            git_fixture_kind = "packages",
            parity = True,
            # Preserve the three exclusive cases from the sealed release roster.
            exclusive_cue = slug != "otel-deprecated-event-snippets",
        )
        names.append(":" + name)
    native.test_suite(name = "otel_git_regressions", tests = names)
