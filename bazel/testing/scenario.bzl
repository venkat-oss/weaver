# SPDX-License-Identifier: Apache-2.0
"""Individually cacheable tests with declared tools and fixture inputs."""

load("@rules_python//python:defs.bzl", "py_test")

_LINUX_X64 = ["@platforms//cpu:x86_64", "@platforms//os:linux"]
_CUE = "@cue_runtime//:cue"
_STOCK = "@weaver_stock//:weaver"
_PACKAGES = "@weaver_packages//:archive"
_CANDIDATE = "//:weaver"

def scenario(name, script, fixtures, parity = False, packages_oracle = False, git_archive = "", git_commit = "", git_fixture_kind = "", exclusive_cue = False, qualification_semconv = False, alternate_profile = "", isolated_loopback = "", manual = False):
    if len([part for part in [git_archive, git_commit, git_fixture_kind] if part]) not in [0, 3]:
        fail("Git archive, commit object, and fixture kind must be declared together")
    if qualification_semconv and (git_fixture_kind != "packages" or not parity or script != "//cue-native:test-qualification-runner.sh"):
        fail("The additional SemConv fixture is only for the pinned qualification runner")
    if isolated_loopback and (isolated_loopback not in ["-", "path", "absolute"] or not parity or git_fixture_kind or packages_oracle or alternate_profile):
        fail("An isolated loopback scenario requires stock and default candidate without Git or Packages")
    downstream = ["@semconv_v140//:archive", ":semconv-v140.commit.b64"] if qualification_semconv else []
    tools = [_CUE] + ([_CANDIDATE, _STOCK] if parity else []) + ([_PACKAGES] if packages_oracle else [])
    if alternate_profile not in ["", "all-off", "no-rego"] or (alternate_profile and not parity):
        fail("Alternate-profile tests require parity and a known profile")
    profile_runfile = ":weaver_scenario_" + alternate_profile.replace("-", "_") if alternate_profile else ""
    if profile_runfile:
        tools.append(profile_runfile)
    py_test(
        name = name,
        srcs = ["run_scenario.py"] + (["loopback_admission.py"] if isolated_loopback else []),
        main = "run_scenario.py",
        args = [
            "$(rlocationpath %s)" % script,
            "$(rlocationpath %s)" % _CUE,
            "$(rlocationpath %s)" % _CANDIDATE if parity else "-",
            "$(rlocationpath %s)" % _STOCK if parity else "-",
            "$(rlocationpath %s)" % _PACKAGES if packages_oracle else "-",
            git_fixture_kind or "-",
            "$(rlocationpath %s)" % git_archive if git_archive else "-",
            "$(rlocationpath %s)" % git_commit if git_commit else "-",
            "exclusive" if exclusive_cue else "standard",
        ] + (["$(rlocationpath %s)" % item for item in downstream] if downstream else ["-", "-"])
          + (["--alternate-profile=" + alternate_profile, "$(rlocationpath %s)" % profile_runfile] if profile_runfile else [])
          + (["--isolated-loopback=" + isolated_loopback] if isolated_loopback else [])
          + ["$(rlocationpaths %s)" % file for file in fixtures],
        data = [script] + tools + fixtures + ([git_archive, git_commit] if git_archive else []) + downstream,
        deps = ["@rules_python//python/runfiles"],
        size = "large" if exclusive_cue else "medium",
        legacy_create_init = 0,
        # The opt-in local-only runner must not claim the shared precompile output.
        precompile = "disabled" if isolated_loopback else "inherit",
        env_inherit = ["WEAVER_LOOPBACK_PARENT_NETNS"] if isolated_loopback else [],
        tags = ["block-network"] + (["manual", "no-remote"] if isolated_loopback else []) + (["exclusive"] if exclusive_cue else []) + (["manual"] if alternate_profile or manual else []),
        target_compatible_with = _LINUX_X64 + (select({
            "//:weaver_all_off": ["@platforms//:incompatible"],
            "//:weaver_paired": ["@platforms//:incompatible"],
            "//:weaver_paired_native": ["@platforms//:incompatible"],
            "//conditions:default": [],
        }) if alternate_profile else []),
    )
