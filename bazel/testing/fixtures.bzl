# SPDX-License-Identifier: Apache-2.0
def scenario_fixtures():
    native.exports_files(
        [".dockerignore", "Dockerfile"],
        visibility = ["//bazel/testing:__pkg__"],
    )
    native.filegroup(
        name = "diagnostic_template_fixture",
        srcs = [
            "defaults/diagnostic_templates/ansi/errors.txt.j2",
            "defaults/diagnostic_templates/ansi/weaver.yaml",
            "defaults/diagnostic_templates/gh_workflow_command/errors.txt.j2",
            "defaults/diagnostic_templates/gh_workflow_command/weaver.yaml",
            "defaults/diagnostic_templates/json/errors.json.j2",
            "defaults/diagnostic_templates/json/weaver.yaml",
        ],
        visibility = ["//bazel/testing:__pkg__"],
    )
    native.filegroup(
        name = "v2_forge_templates",
        srcs = native.glob(["tests/v2_forge/templates/**"], allow_empty = False),
        visibility = ["//bazel/testing:__pkg__"],
    )
    native.filegroup(
        name = "after_resolution_policy_fixture",
        srcs = ["tests/v2_check/after_resolution_error.rego"],
        visibility = ["//bazel/testing:__pkg__"],
    )
    native.filegroup(
        name = "directory_authoring_policy_fixture",
        srcs = ["tests/v2_check_before_resolution/test.yaml"],
        visibility = ["//bazel/testing:__pkg__"],
    )
    native.filegroup(
        name = "authored_span_requirement_fixture",
        srcs = [
            "tests/v2_check_before_resolution/before_resolution_error.rego",
            "tests/v2_check_before_resolution/test.yaml",
        ],
        visibility = ["//bazel/testing:__pkg__"],
    )
    native.filegroup(
        name = "legacy_jq_generator_fixture",
        srcs = [
            "tests/registry_generate/jq_modules/model/registry.yaml",
            "tests/registry_generate/jq_modules/templates/registry/jq_modules/attributes.md",
            "tests/registry_generate/jq_modules/templates/registry/jq_modules/jq/helpers.jq",
            "tests/registry_generate/jq_modules/templates/registry/jq_modules/weaver.yaml",
        ],
        visibility = ["//bazel/testing:__pkg__"],
    )
    native.filegroup(
        name = "v2_forge_model_fixture",
        srcs = ["tests/v2_forge/model/test.yaml"],
        visibility = ["//bazel/testing:__pkg__"],
    )
    native.filegroup(
        name = "external_entity_stability_fixture",
        srcs = [
            "tests/v2_check_entities/dep/manifest.yaml",
            "tests/v2_check_entities/dep/registry.yaml",
            "tests/v2_check_entities/main/manifest.yaml",
            "tests/v2_check_entities/main/registry.yaml",
            "tests/v2_check_entities/main/entity_associations.rego",
        ],
        visibility = ["//bazel/testing:__pkg__"],
    )
    native.filegroup(
        name = "stable_metric_binding_fixture",
        srcs = [
            "tests/v2_check_baseline/base/test.yaml",
            "tests/v2_check_baseline/next/test.yaml",
            "tests/v2_check_baseline/next/comparison_after_resolution_error.rego",
        ],
        visibility = ["//bazel/testing:__pkg__"],
    )
