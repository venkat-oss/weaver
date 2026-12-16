# SPDX-License-Identifier: Apache-2.0

load(":scenario.bzl", "scenario")

_EVOLUTION = ["evolution-from-registry.cue", "evolution.cue", "registry.cue"]
_PROJECTED = ["evolution-projection-seed.cue", "evolution.cue", "registry.cue"]
_IMPORT = ["import-v2.cue", "import-v2.sh", "registry.cue", "testdata/package/publication.cue"]
_PKG = ["testdata/package/cli-parity.cue", "testdata/scalars/package-oracle.cue"]
_POLICY = ["import-v2.cue", "materialized.cue", "package-policy.cue", "registry.cue", "testdata/package/publication.cue"]
_DIFF = ["import-v2.cue", "registry.cue", "testdata/diff/base/manifest.yaml", "testdata/diff/base/model.yaml", "testdata/diff/head/manifest.yaml", "testdata/diff/head/model.yaml"]
_ATTR_PROVIDER = ["read-provider.cue", "read-provider.sh", "testdata/scalars/package-oracle.cue"]
_BRANCH_PROVIDER = ["import-v2.cue", "materialized.cue", "package.cue", "read-attribute-branch.cue", "read-attribute-branch.sh", "registry.cue"]
_MODEL = {
    "before-resolution-policy": ["before-resolution-policy-config.cue", "before-resolution-policy.cue", "before-resolution-rule.cue", "import-v2-with-authoring-policy.sh", "import-v2.cue", "import-v2.sh", "registry.cue"],
    "evolution": _EVOLUTION,
    "evolution-unmapped": _EVOLUTION,
    "grouped-attribute-field-order": ["grouped-attributes.cue", "registry.cue", "testdata/grouped-attribute-field-order/model.cue"],
    "histogram-evolution": _EVOLUTION,
    "int-gauge-evolution": _EVOLUTION,
    "jvm-gc-cause-evolution": _PROJECTED + ["fixtures/jvm-gc-cause-evolution.json"],
    "jvm-thread-daemon-evolution": _PROJECTED + ["fixtures/jvm-thread-daemon-evolution.json"],
    "live-span-event-observations": ["live-span-event-observations.cue"],
    "resolved-model": ["package.cue", "registry.cue", "testdata/entities/registry.cue", "testdata/package/publication.cue"],
    "rollback-cohort": _EVOLUTION + ["evolution-cohort.cue"],
    "rpc-metadata-evolution": _PROJECTED + ["fixtures/rpc-metadata-evolution.json"],
}
_PARITY = {
    "any-template": ["import-v2.cue", "read-provider.cue", "read-provider.sh", "registry.cue", "testdata/any-template/model.yaml", "testdata/package/publication.cue"],
    "arrays": _IMPORT + _ATTR_PROVIDER + ["testdata/arrays/model.yaml"],
    "attribute-groups": _IMPORT + ["materialized.cue", "testdata/attribute-groups/model.yaml", "testdata/scalars/package-oracle.cue"],
    "attribute-provider-direct-leaf": _BRANCH_PROVIDER + ["read-provider.cue", "read-provider.sh", "test-attribute-provider-shared-leaf.sh", "testdata/direct-attribute-leaf/assert.sh"],
    "attribute-provider-shared-leaf": _BRANCH_PROVIDER,
    "authored-span-requirements": _MODEL["before-resolution-policy"] + ["//:authored_span_requirement_fixture"],
    "basic-naming-policy": _POLICY,
    "composed-evolution-cli": [],
    "declarative-metric-binding-policy": _POLICY + ["testdata/package-policy/registry.cue", "testdata/package-policy/violations.cue"],
    "diagnostic-ansi": ["//:after_resolution_policy_fixture"],
    "diagnostic-init": ["//:diagnostic_template_fixture"],
    "diagnostic-json": ["//:after_resolution_policy_fixture"],
    "diff-ansi": _DIFF,
    "diff-json": _DIFF,
    "directory-authoring-policy": ["//:directory_authoring_policy_fixture"],
    "entities": _IMPORT + _PKG + ["testdata/entities/model.yaml", "testdata/entities/registry.cue", "testdata/stats-cli/oracle.cue"],
    "enums": _IMPORT + _ATTR_PROVIDER + ["testdata/enums/model.yaml"],
    "entity-refinements": ["import-v2.cue", "registry.cue", "testdata/entity-refinements/model.yaml", "testdata/scalars/package-oracle.cue"],
    "event-refinement-attributes": _IMPORT + ["materialized.cue", "read-group-provider.cue", "read-group-provider.sh", "testdata/event-refinement-attributes/model.yaml", "testdata/scalars/package-oracle.cue"],
    "event-refinement-metadata": _IMPORT + ["testdata/scalars/package-oracle.cue"],
    "events": _IMPORT + _PKG + ["testdata/events/model.yaml", "testdata/events/registry.cue", "testdata/stats-cli/oracle.cue"],
    "evolution-batch-cli": _PROJECTED + ["evolution-batch.cue", "materialized.cue"],
    "evolution-cli": _PROJECTED + ["materialized.cue"],
    "external-groups": ["import-v2.cue", "read-group-provider.cue", "read-group-provider.sh", "registry.cue", "testdata/external-groups/consumer.yaml", "testdata/external-groups/provider.yaml", "testdata/scalars/package-oracle.cue"],
    "import-v2": ["import-v2.cue", "import-v2.sh", "registry.cue", "testdata/http/attributes.cue", "testdata/http/metric.cue", "testdata/import-cases.cue", "//crates/weaver_resolver:v2_http_registry_fixture"],
    "instruments": _IMPORT + ["stats.cue", "testdata/instruments/model.yaml", "testdata/instruments/registry.cue", "testdata/package/cli-parity.cue"],
    "markdown-links": ["read-provider.cue", "read-provider.sh", "registry.cue", "testdata/dependencies/provider.yaml"],
    "markdown-option-refusals": ["testdata/instruments/registry.cue"],
    "metric-markdown": ["testdata/instruments/model.yaml", "testdata/instruments/registry.cue", ":metric_markdown_fixtures", "//:v2_forge_templates"],
    "metric-refinement-chains": ["import-v2.cue", "registry.cue", "testdata/metric-refinement-chains/model.yaml", "testdata/scalars/package-oracle.cue"],
    "metric-refinements": ["import-v2.cue", "materialized.cue", "registry.cue", "testdata/metric-refinements/model.yaml", "testdata/package/publication.cue", "testdata/scalars/package-oracle.cue"],
    "metric-selectors": ["read-metric-provider.cue", "read-metric-provider.sh", "registry.cue", "testdata/package/cli-parity.cue"],
    "mixed-group-extends": ["import-mixed-result.cue", "import-mixed.cue", "import-mixed.sh", "import-v2.cue", "registry.cue", "testdata/legacy-mixed-extends/base.yaml", "testdata/legacy-mixed-extends/child.yaml", "testdata/legacy-mixed-extends/consumer.yaml", "testdata/legacy-mixed-extends/converted.yaml", "testdata/legacy-mixed-extends/modern.yaml", "testdata/scalars/package-oracle.cue"],
    "package-cli": ["testdata/http/attributes.cue", "testdata/http/metric.cue", "testdata/invalid/dangling.cue", "testdata/package/cli-parity.cue", "testdata/package/publication.cue", "//crates/weaver_resolver:v2_http_registry_fixture"],
    "package-policy": ["testdata/package-policy/frontend-exception.cue", "testdata/package-policy/oracle.cue", "testdata/package-policy/policy.cue", "testdata/package-policy/registry.cue", "testdata/package-policy/violations.cue", "testdata/package/cli-parity.cue", "testdata/package/publication.cue"],
    "policy": ["check-policy.sh", "policy.cue", "registry.cue", "testdata/policy/definition.cue", "testdata/policy/oracle.cue", "testdata/policy/registry.cue", "testdata/policy/used.cue", "//:after_resolution_policy_fixture"],
    "policy-parity-matrix": _POLICY,
    "registry-markdown": ["import-v2.cue", "import-v2.sh", "registry.cue", "testdata/attribute-groups/model.yaml", "testdata/entities/model.yaml", "testdata/instruments/model.yaml", "testdata/spans/model.yaml", "//:v2_forge_templates"],
    "scalars": ["import-v2.cue", "import-v2.sh", "registry.cue", "testdata/package/cli-parity.cue", "testdata/package/publication.cue", "testdata/scalars/model.yaml", "testdata/scalars/package-oracle.cue", "testdata/scalars/registry.cue"],
    "search-cli": ["read-provider.cue", "read-provider.sh", "registry.cue", "testdata/dependencies/provider.yaml", "testdata/dependencies/registry.cue", "testdata/http/attributes.cue", "testdata/http/metric.cue", "testdata/invalid/dangling.cue", "//crates/weaver_resolver:v2_http_registry_fixture"],
    "span-baseline": ["import-v2.cue", "registry.cue", "testdata/package/publication.cue"],
    "span-refinements": ["import-v2.cue", "registry.cue", "testdata/scalars/package-oracle.cue", "testdata/span-refinements/model.yaml"],
    "spans": _IMPORT + _PKG + ["testdata/spans/model.yaml", "testdata/spans/registry.cue", "testdata/stats-cli/oracle.cue"],
    "stats-cli": ["testdata/events/model.yaml", "testdata/http/attributes.cue", "testdata/http/metric.cue", "testdata/instruments/model.yaml", "testdata/instruments/registry.cue", "testdata/invalid/dangling.cue", "testdata/stats-cli/oracle.cue", "//crates/weaver_resolver:v2_http_registry_fixture"],
    "try-both": ["import-v2.cue", "registry.cue", "testdata/instruments/model.yaml", "//:v2_forge_templates"],
    "update-markdown": ["testdata/instruments/model.yaml", "testdata/instruments/registry.cue"],
}
_LOCAL_GENERATORS = {
    "local-attribute-generator": [
        "testdata/local-attributes/registry.cue",
        "testdata/local-attributes/generator/generator.cue",
        "//:legacy_jq_generator_fixture",
    ],
    "local-conditional-markdown": [
        "testdata/local-attributes/registry.cue",
        "testdata/local-conditional-markdown/generator.cue",
        "//crates/weaver_codegen_test:legacy_semconv_registry",
    ],
    "local-markdown-closed-directory": [
    ],
    "local-text-markdown": [
        "testdata/local-attributes/registry.cue",
        "local-text-markdown.cue",
        "testdata/local-text-markdown/generator.cue",
        "testdata/local-text-markdown/README.md",
        "//crates/weaver_codegen_test:legacy_semconv_registry",
    ],
}
_LOCAL_EVOLUTION = {
    "composed-histogram-cli": ["evolution-batch.cue", "evolution-composition.cue", "evolution-projection-seed.cue", "evolution.cue", "registry.cue"],
    "diff-format-oracle": ["testdata/diff/base/manifest.yaml", "testdata/diff/base/model.yaml", "testdata/diff/head/manifest.yaml", "testdata/diff/head/model.yaml"],
    "event-named-selector-oracle": [],
    "legacy-mixed-oracle": ["testdata/legacy-mixed-oracle/consumer.yaml", "testdata/legacy-mixed-oracle/converted.yaml", "testdata/legacy-mixed-oracle/legacy.yaml", "testdata/legacy-mixed-oracle/modern.yaml"],
    "metric-baseline": ["import-v2.cue", "registry.cue", "testdata/package/publication.cue"],
    "named-event-parent": ["read-event-refinement.cue", "read-event-refinement.sh", "registry.cue", "testdata/scalars/package-oracle.cue"],
    "rollback-cohort-cli": [],
    "stats": ["import-v2.cue", "registry.cue", "stats.cue", "testdata/http/attributes.cue", "testdata/http/metric.cue", "testdata/stats.cue", "//crates/weaver_resolver:v2_http_registry_fixture"],
}
_LOCAL_PROVIDER = {
    "attribute-upgrade": ["read-attribute-upgrade.cue", "read-attribute-upgrade.sh", "read-metric-provider.cue", "read-metric-provider.sh", "registry.cue", "testdata/attribute-upgrade-presence/precision.cue", "testdata/attribute-upgrade-presence/presence.cue", "testdata/package/cli-parity.cue"],
    "attribute-use-annotations": ["import-v2.cue", "read-group-provider.cue", "read-group-provider.sh", "read-provider.cue", "read-provider.sh", "registry.cue", "testdata/attribute-use-annotations/consumer.yaml", "testdata/attribute-use-annotations/provider.yaml", "testdata/scalars/package-oracle.cue"],
    "dependencies": ["materialized.cue", "read-provider.cue", "read-provider.sh", "registry.cue", "testdata/dependencies/consumer.yaml", "testdata/dependencies/provider.yaml", "testdata/dependencies/registry.cue", "testdata/package/cli-parity.cue"],
    "diamond": ["materialized.cue", "package.cue", "read-metric-provider.cue", "read-metric-provider.sh", "registry.cue", "testdata/dependencies/provider.yaml", "testdata/diamond/registry.cue", "testdata/package/cli-parity.cue"],
    "event-refinement-reader": ["read-event-refinement.cue", "read-event-refinement.sh", "registry.cue", "testdata/event-refinement-reader/provider.yaml"],
    "imported-entity-associations": ["//crates/weaver_resolver:imported_entity_associations_fixture", "materialized.cue", "read-metric-provider.cue", "read-metric-provider.sh", "registry.cue", "testdata/package/cli-parity.cue"],
    "offline-entity-readback": ["//crates/weaver_resolver:offline_entity_readback_fixture", "materialized.cue", "package.cue", "read-metric-provider.cue", "read-metric-provider.sh", "registry.cue", "testdata/package/cli-parity.cue"],
    "transitive": ["materialized.cue", "package.cue", "read-metric-provider.cue", "read-metric-provider.sh", "registry.cue", "testdata/dependencies/consumer.yaml", "testdata/dependencies/provider.yaml", "testdata/package/cli-parity.cue", "testdata/scalars/package-oracle.cue", "testdata/transitive/registry.cue"],
}
_LOCAL_STAGED = {
    "staged-authored-direct-group": ["//crates/weaver_resolver:staged_public_group_fixtures", "import-v2.cue", "locked-stock-graph.py", "package.cue", "package.sh", "registry.cue", "staged-authored-direct-group.cue", "staged-dependency-graph.cue", "staged-dependency-payload.cue", "staged-public-group-host.cue", "staged-public-group-offer.cue", "verify-dependencies.cue"],
    "staged-base-selector-relay": ["//crates/weaver_resolver:staged_authored_fixtures", "locked-stock-graph.py", "package-staged-base-selectors.sh", "package.cue", "package.sh", "registry.cue", "staged-base-selectors.cue", "staged-dependency-graph.cue", "staged-dependency-payload-oracle.py", "staged-dependency-payload.cue", "verify-dependencies.cue"],
    "staged-base-selectors": ["locked-stock-graph.py", "package-staged-base-selectors.sh", "package.cue", "package.sh", "registry.cue", "staged-base-selectors.cue", "staged-dependency-graph.cue", "staged-dependency-payload-oracle.py", "staged-dependency-payload.cue", "verify-dependencies.cue"],
    "staged-dependency-graph": ["//crates/weaver_resolver:staged_graph_fixtures", "registry.cue", "staged-dependency-graph.cue"],
    "staged-dependency-payload": ["//crates/weaver_resolver:staged_payload_fixtures", "locked-stock-graph.py", "registry.cue", "staged-dependency-graph.cue", "staged-dependency-payload-oracle.py", "staged-dependency-payload.cue"],
    "staged-event-base-snapshot": ["locked-stock-graph.py", "registry.cue", "staged-dependency-graph.cue", "staged-dependency-payload.cue"],
    "staged-metric-package": ["//crates/weaver_resolver:staged_payload_fixtures", "locked-stock-graph.py", "materialized.cue", "package-policy.cue", "package-staged-metric.sh", "package.cue", "package.sh", "registry.cue", "staged-dependency-graph.cue", "staged-dependency-payload-oracle.py", "staged-dependency-payload.cue", "staged-metric-package.cue", "test-staged-dependency-payload.sh", "verify-dependencies.cue"],
    "staged-mixed-event-selectors": ["locked-stock-graph.py", "package-staged-base-selectors.sh", "package.cue", "package.sh", "registry.cue", "staged-base-selectors.cue", "staged-dependency-graph.cue", "staged-dependency-payload.cue", "verify-dependencies.cue"],
    "staged-owner-choice": ["//crates/weaver_resolver:staged_authored_fixtures", "locked-stock-graph.py", "registry.cue", "staged-dependency-graph.cue", "staged-dependency-payload-oracle.py", "staged-dependency-payload.cue"],
    "staged-paired-package": ["//crates/weaver_resolver:staged_payload_fixtures", "_package-staged-diamond.sh", "locked-stock-graph.py", "materialized.cue", "package-policy.cue", "package-staged-paired.sh", "package.cue", "package.sh", "registry.cue", "staged-dependency-graph.cue", "staged-dependency-payload-oracle.py", "staged-dependency-payload.cue", "staged-paired-package.cue", "staged-span-owner.cue", "test-staged-dependency-payload.sh", "verify-dependencies.cue"],
    "staged-paired-relay": ["//crates/weaver_resolver:staged_authored_fixtures", "_package-staged-diamond.sh", "locked-stock-graph.py", "package-staged-paired.sh", "package.cue", "package.sh", "registry.cue", "staged-dependency-graph.cue", "staged-dependency-payload-oracle.py", "staged-dependency-payload.cue", "staged-paired-package.cue", "staged-span-owner.cue", "verify-dependencies.cue"],
    "staged-public-group-package": ["//crates/weaver_resolver:staged_public_group_fixtures", "locked-stock-graph.py", "package.cue", "registry.cue", "staged-dependency-graph.cue", "staged-dependency-payload.cue", "staged-public-group-offer.cue"],
    "staged-shared-span-package": ["_package-staged-diamond.sh", "locked-stock-graph.py", "package-staged-shared-span.sh", "package.cue", "package.sh", "registry.cue", "staged-dependency-graph.cue", "staged-dependency-payload-oracle.py", "staged-dependency-payload.cue", "staged-shared-span-package.cue", "staged-span-owner.cue", "verify-dependencies.cue"],
    "staged-span-owner": ["//crates/weaver_resolver:staged_payload_fixtures", "locked-stock-graph.py", "registry.cue", "staged-dependency-graph.cue", "staged-dependency-payload-oracle.py", "staged-dependency-payload.cue", "staged-span-owner-input.cue", "staged-span-owner.cue", "test-staged-dependency-payload.sh", "verify-staged-span.sh"],
    "staged-span-package": ["//crates/weaver_resolver:staged_authored_fixtures", "_package-staged-diamond.sh", "locked-stock-graph.py", "package-staged-span.sh", "package.cue", "package.sh", "registry.cue", "staged-dependency-graph.cue", "staged-dependency-payload-oracle.py", "staged-dependency-payload.cue", "staged-span-owner.cue", "staged-span-package.cue", "verify-dependencies.cue"],
}
_LOCAL_REPLAY = {
    "advice-preprocessor": ["testdata/live-check-oracle/matcher.toml", "testdata/live-check-oracle/registry/manifest.yaml", "testdata/live-check-oracle/registry/model.yaml", "testdata/live-check-oracle/samples.json"],
    "emit-span": ["import-v2.cue", "registry.cue", "testdata/span-refinements/model.yaml"],
    "live-advice-format-cli": ["import-v2.cue", "registry.cue", "testdata/live-advice-namespace/matcher.toml", "testdata/live-advice-namespace/registry/manifest.yaml", "testdata/live-advice-namespace/registry/model.yaml"],
    "live-advice-format-oracle": ["import-v2.cue", "live-advice-format.cue", "live-advice.cue", "live-check.cue", "materialized.cue", "registry.cue", "testdata/live-advice-namespace/matcher.toml", "testdata/live-advice-namespace/registry/manifest.yaml", "testdata/live-advice-namespace/registry/model.yaml"],
    "live-advice-namespace": ["import-v2.cue", "live-advice.cue", "registry.cue", "testdata/live-advice-namespace/matcher.toml", "testdata/live-advice-namespace/registry/manifest.yaml", "testdata/live-advice-namespace/registry/model.yaml", "testdata/live-advice-namespace/samples.json"],
    "live-advice-namespace-shape-oracle": ["import-v2.cue", "live-advice-namespace-shape.cue", "live-advice.cue", "live-check.cue", "live-namespace-rule.cue", "materialized.cue", "registry.cue", "testdata/live-advice-namespace/matcher.toml", "testdata/live-advice-namespace/registry/manifest.yaml", "testdata/live-advice-namespace/registry/model.yaml"],
    "live-advice-span-event-oracle": ["import-v2.cue", "registry.cue", "testdata/live-advice-namespace/matcher.toml", "testdata/live-advice-namespace/registry/manifest.yaml", "testdata/live-advice-namespace/registry/model.yaml"],
    "live-check-cli": ["import-v2.cue", "registry.cue", "testdata/live-check-oracle/matcher.toml", "testdata/live-check-oracle/registry/manifest.yaml", "testdata/live-check-oracle/registry/model.yaml", "testdata/live-check-oracle/samples.json", "testdata/live-check-oracle/scoped.toml"],
    "live-check-oracle": ["testdata/live-check-oracle/matcher.toml", "testdata/live-check-oracle/registry/manifest.yaml", "testdata/live-check-oracle/registry/model.yaml", "testdata/live-check-oracle/samples.json", "testdata/live-check-oracle/scoped.toml"],
    "live-metric-points-replay": ["import-v2.cue", "registry.cue"],
    "live-metric-replay": ["import-v2.cue", "registry.cue"],
    "live-span-event-cli": ["import-v2.cue", "registry.cue", "testdata/live-advice-namespace/matcher.toml", "testdata/live-advice-namespace/registry/manifest.yaml", "testdata/live-advice-namespace/registry/model.yaml"],
}
_LOCAL_GRAPH = {
    "dependency-graph": ["dependency-graph.cue", "registry.cue"],
    "dependency-graph-oracle": [],
    "import-mixed": ["import-mixed-result.cue", "import-mixed.cue", "import-mixed.sh", "import-v2.cue", "registry.cue", "testdata/legacy-mixed-oracle/consumer.yaml", "testdata/legacy-mixed-oracle/legacy.yaml", "testdata/legacy-mixed-oracle/modern.yaml", "testdata/package/cli-parity.cue", "testdata/scalars/package-oracle.cue"],
    "legacy-direct-annotations": ["import-mixed-result.cue", "import-mixed.cue", "import-mixed.sh", "import-v2.cue", "import-v2.sh", "package.cue", "package.sh", "registry.cue"],
    "mixed-base-signals": ["import-mixed-result.cue", "import-mixed.cue", "import-mixed.sh", "import-v2.cue", "registry.cue", "testdata/legacy-mixed-signals/consumer.yaml", "testdata/legacy-mixed-signals/converted.yaml", "testdata/legacy-mixed-signals/legacy.yaml", "testdata/legacy-mixed-signals/modern.yaml", "testdata/scalars/package-oracle.cue"],
    "mixed-provider-graph-oracle": [],
    "mixed-relay-four-bound": ["mixed-relay-selection.cue", "package.cue", "read-mixed-relay.cue", "read-mixed-relay.sh", "registry.cue"],
    "mixed-relay-reader": ["mixed-relay-selection.cue", "package.cue", "read-mixed-relay.cue", "read-mixed-relay.sh", "registry.cue"],
    "mixed-relay-rivals": ["mixed-relay-selection.cue", "package.cue", "read-mixed-relay.cue", "read-mixed-relay.sh", "registry.cue"],
    "mixed-relay-shared-leaf": ["mixed-relay-selection.cue", "package.cue", "read-mixed-relay.cue", "read-mixed-relay.sh", "registry.cue"],
    "shared-leaf-diamond": ["package.cue", "read-shared-leaf-diamond.sh", "registry.cue", "shared-leaf-diamond.cue"],
    "shared-leaf-diamond-attribute": ["package.cue", "read-shared-leaf-diamond.sh", "registry.cue", "shared-leaf-diamond.cue", "test-shared-leaf-diamond.sh"],
    "shared-leaf-diamond-two-attributes": ["package.cue", "read-shared-leaf-diamond.sh", "registry.cue", "shared-leaf-diamond.cue", "test-shared-leaf-diamond.sh"],
    "verify-dependencies-cli": ["//crates/weaver_resolver:staged_payload_fixtures", "locked-stock-graph.py", "registry.cue", "staged-dependency-graph.cue", "staged-dependency-payload-oracle.py", "staged-dependency-payload.cue", "test-staged-dependency-payload.sh"],
}
_LOCAL_DIRECTORY_MODEL = {
    "event-parent-upgrade-oracle": ["read-attribute-upgrade.cue", "read-attribute-upgrade.sh", "read-event-parent.cue", "read-event-parent.sh", "registry.cue", "testdata/scalars/package-oracle.cue"],
    "event-wildcard-oracle": ["read-event-catalog.cue", "read-event-catalog.sh", "registry.cue", "testdata/package/cli-parity.cue"],
    "explicit-cue-finding-filters": ["import-v2.cue", "locked-stock-graph.py", "materialized.cue", "package-policy.cue", "registry.cue", "staged-dependency-payload-oracle.py"],
    "forge-event-binding-brief": ["//:v2_forge_model_fixture", "import-v2.cue", "package.cue", "package.sh", "registry.cue", "stats.cue"],
    "group-upgrade-oracle": ["import-v2.cue", "read-attribute-upgrade.cue", "read-attribute-upgrade.sh", "read-group-provider.cue", "read-group-provider.sh", "registry.cue", "testdata/scalars/package-oracle.cue"],
    "grouped-attributes-code-generation": ["grouped-attributes.cue", "import-v2.cue", "registry.cue"],
    "native-directory-check": ["//:authored_span_requirement_fixture"],
    "native-directory-manifest-metadata": ["directory-check.cue", "directory-manifest.cue", "directory-publication.cue", "import-v2.cue", "materialized.cue", "package.cue", "registry.cue"],
    "native-directory-maturity": ["directory-check.cue", "directory-manifest.cue", "directory-publication.cue", "import-v2.cue", "materialized.cue", "package.cue", "registry.cue"],
    "native-directory-package": ["//:directory_authoring_policy_fixture", "testdata/attribute-groups/model.yaml"],
    "private-entity-visibility": ["//crates/weaver_resolver:private_entity_visibility_fixture", "import-v2.cue", "package.cue", "package.sh", "read-association-provider.cue", "read-association-provider.sh", "registry.cue", "stats.cue"],
    "v2-authored-group-discriminants": ["directory-check.cue", "import-v2.cue", "locked-stock-graph.py", "package.cue", "registry.cue"],
}
_LOCAL_CLI_SURFACES = {
    "mcp-cli": ["testdata/events/model.yaml", "testdata/events/registry.cue", "testdata/mcp-oracle/verify.py"],
    "mcp-exact-advice-oracle": ["//crates/weaver_mcp:stdio_oracle_fixture", "import-v2.cue", "locked-stock-graph.py", "mcp-exact-advice-plan.cue", "mcp-exact-advice.cue", "registry.cue", "staged-dependency-payload-oracle.py", "testdata/events/model.yaml"],
    "mcp-native-startup-snapshot": ["//crates/weaver_mcp:stdio_oracle_fixture", "testdata/events/model.yaml", "testdata/events/registry.cue"],
    "package": ["//crates/weaver_resolver:v2_http_registry_fixture", "package.cue", "package.sh", "registry.cue", "testdata/http/attributes.cue", "testdata/http/metric.cue", "testdata/invalid/dangling.cue", "testdata/package/oracle.cue", "testdata/package/publication.cue", "testdata/package/unadorned-attribute.cue"],
    "published-dependency-witness": ["//crates/weaver_resolver:staged_payload_fixtures", "locked-stock-graph.py", "published-dependency-witness-oracle.py", "published-dependency-witness.cue", "registry.cue", "staged-dependency-graph.cue", "staged-dependency-payload-oracle.py", "staged-dependency-payload.cue"],
    "published-metric-span-readback": ["//crates/weaver_resolver:staged_payload_fixtures", "locked-stock-graph.py", "published-dependency-witness.cue", "published-metric-span-readback.cue", "registry.cue", "staged-dependency-graph.cue", "staged-dependency-payload-oracle.py", "staged-dependency-payload.cue", "test-staged-dependency-payload.sh"],
    "resolve-cli": ["testdata/events/model.yaml", "testdata/events/registry.cue", "testdata/package-policy/policy.cue", "testdata/package-policy/registry.cue", "testdata/package-policy/violations.cue", "testdata/resolve-oracle/verify.py"],
    "v1-nested-span-extends": ["import-mixed-result.cue", "import-mixed.cue", "import-mixed.sh", "import-v2.cue", "package.cue", "package.sh", "registry.cue"],
    "v1-omitted-bindings": ["import-mixed-result.cue", "import-mixed.cue", "import-mixed.sh", "import-v2.cue", "package.cue", "package.sh", "registry.cue"],
    "v1-private-helper-annotations": ["import-mixed-result.cue", "import-mixed.cue", "import-mixed.sh", "import-v2.cue", "package.cue", "package.sh", "registry.cue"],
    "v1-same-kind-span-extends": ["import-mixed-result.cue", "import-mixed.cue", "import-mixed.sh", "import-v2.cue", "package.cue", "package.sh", "registry.cue"],
}
_LOCAL_MISC = {
    "rename-target-resolution": ["import-v2.cue", "package.cue", "read-provider.cue", "read-provider.sh", "registry.cue"],
    "stock-public-group-reexport": ["//crates/weaver_resolver:staged_public_group_fixtures", "//crates/weaver_resolver:stock_public_group_consumer_fixture", "//docs:usage.md", "import-v2.cue", "locked-stock-graph.py", "package.cue", "package.sh", "registry.cue", "staged-authored-direct-group.cue", "staged-dependency-graph.cue", "staged-dependency-payload.cue", "staged-public-group-offer.cue", "staged-public-group-reexport-host.cue", "staged-public-group-reexport.cue", "verify-dependencies.cue"],
    "diagnostic-retirement-boundary": ["//:diagnostic_template_fixture", "testdata/events/model.yaml"],
    "emit-oracle": ["import-v2.cue", "registry.cue"],
    "engine-disposition-oracle": ["qualify-engine-disposition.py", "testdata/package-policy/policy.cue", "testdata/package-policy/registry.cue", "testdata/package-policy/violations.cue"],
    "external-entity-stability-policy": ["//:external_entity_stability_fixture", "import-v2.cue", "materialized.cue", "package-policy.cue", "read-association-provider.cue", "read-association-provider.sh", "registry.cue"],
    "external-live-advice": ["import-v2.cue", "live-advice.cue", "live-organization-policy-config.cue", "live-organization-policy.cue", "registry.cue", "testdata/live-advice-namespace/matcher.toml", "testdata/live-advice-namespace/registry/manifest.yaml", "testdata/live-advice-namespace/registry/model.yaml"],
    "locked-stock-graph": ["//crates/weaver_resolver:locked_graph_additional_fixtures", "//crates/weaver_resolver:staged_payload_fixtures", "locked-stock-graph.py"],
    "otel-entity-generate": ["testdata/instruments/registry.cue"],
    "registry-model-smoke": ["//crates/weaver_resolver:v2_expected_schema_fixture", "registry.cue", "testdata/http/attributes.cue", "testdata/http/metric.cue", "testdata/invalid/conflict.cue", "testdata/invalid/dangling.cue", "testdata/invalid/refinement.cue", "testdata/invalid/unknown-field.cue", "testdata/reference.cue"],
    "span-sampling-presence-policy": ["//crates/weaver_resolver:staged_authored_fixtures", "_package-staged-diamond.sh", "locked-stock-graph.py", "materialized.cue", "package-policy.cue", "package-staged-span.sh", "package.cue", "package.sh", "registry.cue", "staged-dependency-graph.cue", "staged-dependency-payload-oracle.py", "staged-dependency-payload.cue", "staged-span-owner.cue", "staged-span-package.cue", "verify-dependencies.cue"],
    "stable-metric-binding-comparison": ["//:stable_metric_binding_fixture", "import-v2.cue", "locked-stock-graph.py", "materialized.cue", "package-policy.cue", "policy-baseline.cue", "registry.cue", "staged-dependency-payload-oracle.py"],
    "v2-metric-config-annotations": ["//crates/weaver_resolver:v2_metric_config_fixture", "import-v2.cue", "package.cue", "package.sh", "registry.cue"],
}
_NAMES = {"arrays": "typed_arrays_test", "policy-parity-matrix": "policy_parity_test"}

def _labels(paths):
    return [p if p.startswith("//") else "//cue-native" + (p if p.startswith(":") else ":" + p) for p in paths]

def declare_scenarios():
    for suite, recipes, parity in [("model_regressions", _MODEL, False), ("parity", _PARITY, True), ("local_evolution_regressions", _LOCAL_EVOLUTION, True), ("local_generator_regressions", _LOCAL_GENERATORS, True), ("local_provider_regressions", _LOCAL_PROVIDER, True), ("local_staged_regressions", _LOCAL_STAGED, True), ("local_replay_regressions", _LOCAL_REPLAY, True), ("local_graph_regressions", _LOCAL_GRAPH, True), ("local_directory_model_regressions", _LOCAL_DIRECTORY_MODEL, True), ("local_cli_surfaces_regressions", _LOCAL_CLI_SURFACES, True), ("local_misc_regressions", _LOCAL_MISC, True)]:
        tests = []
        for slug, files in recipes.items():
            name = _NAMES.get(slug, slug.replace("-", "_") + "_test")
            scenario(
                name = name,
                script = "//cue-native:" + ("test.sh" if slug == "registry-model-smoke" else "test-" + slug + ".sh"),
                fixtures = _labels(files),
                parity = parity,
                packages_oracle = slug == "basic-naming-policy",
            )
            tests.append(":" + name)
        native.test_suite(name = suite, tests = tests)
