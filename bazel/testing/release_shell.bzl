# SPDX-License-Identifier: Apache-2.0
load("@rules_python//python:defs.bzl", "py_test")

def release_shell_tests():
    base = ["@platforms//cpu:x86_64", "@platforms//os:linux"]
    extra_env = ["WEAVER_SOURCE_ROOT", "WEAVER_PACKAGES", "WEAVER_SEMCONV_V140"]
    tools = ["//:weaver", "@weaver_stock//:weaver", "@cue_runtime//:cue", "//cue-native:qualify-shell-scenarios.py"]
    for name, profile, extra, profile_constraints in [
        ("release_shell_test", "default", [], select({
            "//:weaver_all_off": ["@platforms//:incompatible"],
            "//:weaver_paired_native": ["@platforms//:incompatible"],
            "//conditions:default": [],
        })),
        ("release_all_off_test", "all-off", ["WEAVER_ALL_OFF_PREDECESSOR", "WEAVER_ALL_OFF_PREDECESSOR_CUE"], select({
            "//:weaver_all_off": [],
            "//conditions:default": ["@platforms//:incompatible"],
        })),
    ]:
        py_test(
            name = name,
            srcs = ["run_release_shell.py"],
            main = "run_release_shell.py",
            args = [profile] + ["$(rlocationpath %s)" % tool for tool in tools],
            data = tools,
            deps = ["@rules_python//python/runfiles"],
            size = "enormous",
            timeout = "eternal",
            env_inherit = extra_env + extra,
            legacy_create_init = 0,
            tags = ["exclusive", "local", "manual", "no-cache"],
            target_compatible_with = base + profile_constraints,
        )
