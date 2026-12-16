# SPDX-License-Identifier: Apache-2.0
"""Historical regressions that need a pinned Git tree, not repository history."""

load(":scenario.bzl", "scenario")

_SEMCONV_IMPORT = ["registry.cue", "import-mixed.sh", "import-mixed.cue", "import-mixed-result.cue", "import-v2.cue"]
_PACKAGES_POLICY = ["import-v2.cue", "materialized.cue", "package-policy.cue", "registry.cue"]
_HEAVY = ["v1-oracle-release-candidate-span"]

_SEMCONV = {
    "v1-attribute-deprecation": ["package.sh", "package.cue"],
    "v1-cicd-spans": ["package.sh", "package.cue"],
    "v1-device-lifecycle-event": ["package.sh", "package.cue"],
    "v1-entity-demotion": ["import-v2.sh", "materialized.cue", "//crates/weaver_resolver:v2_entity_demotion_fixture"],
    "v1-named-entity-ingress": ["materialized.cue"],
    "v1-private-url-tag": ["package.sh", "package.cue"],
    "v1-signalr-authoring": ["package.sh", "package.cue"],
    "v1-oracle-release-candidate-span": ["package.sh", "package.cue"],
}

_PACKAGES = {
    "attribute-compatibility-scope": ["policy-baseline.cue"],
    "attribute-namespace-policy": [],
    "constant-naming-policy": ["testdata/package/publication.cue"],
    "metric-naming-policy-scope": [],
    "signal-code-generation-exclusion": [],
    "signal-stability-policy-scope": [],
    "span-policy-scope": ["policy-baseline.cue"],
    "unbounded-attributes": ["package.cue", "read-provider.sh", "read-provider.cue"],
}

_PACKAGES_EXTRA = {
    "qualification-runner": ["qualify-shell-scenarios.py"],
    "official-association-resolution": ["association_resolution_evidence.py", "testdata/official-policy/ledger.json"],
    "attribute-type-baseline": ["policy-baseline.cue"],
    "authored-enum-policy": ["authored-enum-policy.cue"],
    "code-generation-attributes": ["package.cue", "read-provider.sh", "read-provider.cue", "read-attribute-upgrade.sh", "read-attribute-upgrade.cue"],
    "entity-group-compatibility": ["policy-baseline.cue"],
    "entity-refinement-exceptions": ["policy-baseline.cue", "package.cue"],
    "event-binding-baseline": ["policy-baseline.cue"],
    "event-compatibility-official": ["policy-baseline.cue"],
    "explained-requirements": ["testdata/package/publication.cue", "package.sh", "package.cue", "read-group-provider.sh", "read-group-provider.cue", "policy-baseline.cue", "import-v2.sh"],
    "metric-binding-additions": [],
    "official-enum-id-boundary": ["testdata/official-policy/ledger.json", "qualify-official-policy.py", "enum_id_boundary_evidence.py", "association_resolution_evidence.py", "authored-enum-policy.cue", "policy-baseline.cue"],
    "otel-attribute-import": ["qualify-otel-attribute-pages.sh", "package.cue", "metric-markdown.cue", "registry-markdown.cue", "markdown-links.cue", "otel-span-markdown.cue", "otel-entity-markdown.cue", "otel-attribute-pages.cue"],
    "otel-multi-upstream": ["qualify-otel-multi-upstream.sh", "read-provider.sh", "read-provider.cue", "metric-markdown.cue", "registry-markdown.cue", "markdown-links.cue", "otel-span-markdown.cue", "otel-span-pages.cue"],
    "reference-attributes": ["testdata/package/publication.cue"],
}

_SEMCONV_EXTRA = {
    "v1-direct-metric-note-inheritance": ["package.cue"],
    "v1-elasticsearch-parent-stability": ["package.cue", "package.sh"],
    "v1-enum-import": ["package.cue", "package.sh", "testdata/scalars/package-oracle.cue"],
    "v1-event-body-preview": ["v1-event-body-preview.cue"],
    "v1-event-body-refusal-boundary": ["directory-legacy-stage.cue"],
    "v1-gen-ai-event-body-preview": ["v1-event-body-preview.cue"],
    "v1-metric-code-generation": ["package.cue", "package.sh", "testdata/scalars/package-oracle.cue"],
    "v1-obsoleted-entity-demotion": ["directory-legacy-stage.cue", "package.cue", "package.sh"],
    "v1-release-candidate-event": ["package.cue", "package.sh"],
    "v1-rpc-metric-release-candidate": ["package.cue", "package.sh", "import-v2.sh"],
    "v1-span-binding-stability": ["package.cue", "package.sh"],
    "v1-structured-event-deprecation": ["package.cue", "package.sh"],
}

_SEMCONV_DIRECTORY = {
    "code-location-evolution": ["evolution-batch.cue", "evolution-cohort.cue", "evolution-projection-seed.cue", "evolution.cue", "registry.cue"],
    "cue-v1-directory-package": ["//crates/weaver_resolver:v1_prefix_refs_fixture"],
    "cue-v1-local-check": ["//crates/weaver_resolver:v1_prefix_refs_fixture"],
    "cue-v1-recursive-directory": [],
    "v1-directory-source-archive": [],
}

_SEMCONV_LONG = {
    "v1-db-deprecation-provenance": ["package.cue", "package.sh"],
    "v1-db-helper-sampling": ["package.cue", "package.sh"],
    "v1-mcp-helper-note-inheritance": ["package.cue", "import-v2.sh"],
    "v1-metric-deprecation": ["package.cue", "package.sh"],
    "v1-private-helper-extends": ["package.cue", "package.sh"],
}

def snapshot_cohorts():
    for suite, kind, archive, commit, shared, recipes in [
        ("semconv_snapshot_regressions", "semconv_v140", "@semconv_v140//:archive", ":semconv-v140.commit.b64", _SEMCONV_IMPORT, _SEMCONV),
        ("semconv_snapshot_extra_regressions", "semconv_v140", "@semconv_v140//:archive", ":semconv-v140.commit.b64", _SEMCONV_IMPORT, _SEMCONV_EXTRA),
        ("semconv_snapshot_long_regressions", "semconv_v140", "@semconv_v140//:archive", ":semconv-v140.commit.b64", _SEMCONV_IMPORT, _SEMCONV_LONG),
        ("semconv_snapshot_directory_regressions", "semconv_v140", "@semconv_v140//:archive", ":semconv-v140.commit.b64", [], _SEMCONV_DIRECTORY),
        ("packages_snapshot_policy_regressions", "packages", "@weaver_packages//:archive", ":packages.commit.b64", _PACKAGES_POLICY, _PACKAGES),
        ("packages_snapshot_extra_regressions", "packages", "@weaver_packages//:archive", ":packages.commit.b64", _PACKAGES_POLICY, _PACKAGES_EXTRA),
    ]:
        names = []
        heavy = []
        for slug, fixtures in recipes.items():
            name = slug.replace("-", "_") + "_test"
            scenario(
                name = name,
                script = "//cue-native:test-" + slug + ".sh",
                fixtures = [path if path.startswith("//") else "//cue-native:" + path for path in shared + fixtures],
                git_archive = archive,
                git_commit = commit,
                git_fixture_kind = kind,
                parity = True,
                qualification_semconv = slug == "qualification-runner",
                manual = slug == "v1-db-helper-sampling",
                exclusive_cue = slug in _HEAVY or slug in _SEMCONV_LONG,
            )
            if slug in _HEAVY or slug in _SEMCONV_LONG:
                heavy.append(":" + name)
            else:
                names.append(":" + name)
        if names:
            native.test_suite(name = suite, tests = names)
        if heavy:
            native.test_suite(name = suite if suite == "semconv_snapshot_long_regressions" else "semconv_snapshot_exclusive_regressions", tests = heavy)

    # Explicit only until the original memory profile can be qualified on a
    # worker with enough free RAM. Keep both original watchdogs unchanged.
    scenario(
        name = "v1_genai_span_extends_test",
        script = "//cue-native:test-v1-genai-span-extends.sh",
        fixtures = ["//cue-native:" + path for path in _SEMCONV_IMPORT + ["package.sh", "package.cue"]],
        git_archive = "@semconv_v140//:archive",
        git_commit = ":semconv-v140.commit.b64",
        git_fixture_kind = "semconv_v140",
        parity = True,
        exclusive_cue = True,
        manual = True,
    )
