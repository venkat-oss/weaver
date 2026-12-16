# SPDX-License-Identifier: Apache-2.0
"""Release profiles and private scenario feature selections."""

def legacy(features_or_deps):
    return select({
        "//:weaver_all_off": [],
        "//bazel/testing:scenario_all_off": [],
        "//:weaver_paired_native": [],
        "//conditions:default": features_or_deps,
    })

def legacy_rego(features_or_deps):
    return select({
        "//:weaver_all_off": [],
        "//:weaver_paired_native": [],
        "//bazel/testing:scenario_all_off": [],
        "//bazel/testing:scenario_no_rego": [],
        "//conditions:default": features_or_deps,
    })

def legacy_only():
    return select({
        "//:weaver_all_off": ["@platforms//:incompatible"],
        "//bazel/testing:scenario_all_off": ["@platforms//:incompatible"],
        "//:weaver_paired_native": ["@platforms//:incompatible"],
        "//conditions:default": [],
    })

def root_features():
    return select({
        "//:weaver_all_off": ["crypto-ring"],
        "//bazel/testing:scenario_all_off": ["crypto-ring"],
        "//bazel/testing:scenario_no_rego": ["crypto-ring", "legacy-jinja", "legacy-jq"],
        "//:weaver_paired": ["crypto-ring", "legacy-compat", "legacy-jinja", "legacy-jq", "legacy-rego", "paired-local-v2-stats"],
        "//:weaver_paired_native": ["crypto-ring", "paired-local-v2-stats-native-only"],
        "//conditions:default": ["crypto-ring", "default", "legacy-jinja", "legacy-jq", "legacy-rego"],
    })

def with_ui(regular, omitted = []):
    return select({
        "//:weaver_paired_native": omitted,
        "//conditions:default": regular,
    })
