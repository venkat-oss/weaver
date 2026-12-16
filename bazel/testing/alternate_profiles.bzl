# SPDX-License-Identifier: Apache-2.0
"""Opt-in exact parity tests using distinctly configured canonical Weaver binaries."""

load(":scenario.bzl", "scenario")

_SETTING = "//bazel/testing:scenario_artifact_profile"

def _setting_impl(_ctx):
    return []

_profile_setting = rule(
    implementation = _setting_impl,
    build_setting = config.string(flag = False),
)

def _profile_impl(_settings, attr):
    return {_SETTING: attr.profile}

_profile_transition = transition(implementation = _profile_impl, inputs = [], outputs = [_SETTING])

def _copy_impl(ctx):
    configured_targets = ctx.split_attr.candidate
    if len(configured_targets) != 1:
        fail("Expected one alternate configuration for canonical //:weaver")
    configured = configured_targets.values()[0][DefaultInfo].files_to_run.executable
    if configured == None:
        fail("Configured //:weaver did not provide its executable")
    # A copy, not an alias/symlink: common canonical bazel-out names must not
    # collide in runfiles, and the runner need not resolve a hidden raw path.
    output = ctx.actions.declare_file(ctx.label.name + ".elf")
    ctx.actions.run_shell(
        inputs = [configured],
        outputs = [output],
        arguments = [configured.path, output.path],
        command = 'cp -- "$1" "$2" && chmod 0755 "$2"',
        mnemonic = "StageWeaverProfile",
    )
    return [DefaultInfo(files = depset([output]), runfiles = ctx.runfiles(files = [output]))]

_copy_profile = rule(
    implementation = _copy_impl,
    attrs = {
        "candidate": attr.label(mandatory = True, cfg = _profile_transition),
        "profile": attr.string(mandatory = True, values = ["all-off", "no-rego"]),
        "_allowlist_function_transition": attr.label(default = "@bazel_tools//tools/allowlists/function_transition_allowlist"),
    },
)

_PACKAGES = "@weaver_packages//:archive"
_V2 = ["registry.cue", "import-v2.cue"]
_PACKAGE = ["registry.cue", "package.cue", "package.sh"]
_POLICY = ["materialized.cue", "package-policy.cue"]
_ORACLE = ["locked-stock-graph.py", "staged-dependency-payload-oracle.py"]

_CASES = {
    "local-attribute-tree": ("all-off", False, _V2 + ["grouped-attributes.cue", "local-attribute-tree.cue", "//:v2_forge_model_fixture", "//:v2_forge_templates"]),
    "local-flat-files": ("all-off", False, ["registry.cue", "local-flat-files.cue"]),
    "local-metric-tree": ("all-off", False, _V2 + ["grouped-metrics.cue", "local-metric-tree.cue", "testdata/instruments/model.yaml", "//:v2_forge_templates"]),
    "local-schema-url-generator": ("all-off", False, []),
    "policy-package-effects": ("no-rego", True, _V2 + _POLICY + _ORACLE),
    "schema-publication-denial": ("all-off", False, ["registry.cue"] + _POLICY),
    "stats-authored-manifest-name": ("all-off", False, _V2 + ["directory-check.cue", "directory-manifest.cue", "stats.cue", "stats-manifest-source.cue", "//crates/weaver_resolver:authored_stats_manifest_fixture"]),
    "v2-attribute-experimental-alias": ("no-rego", True, _V2 + _PACKAGE + _POLICY + _ORACLE),
    "v2-privacy-sensitivity": ("all-off", True, _V2 + _PACKAGE + _POLICY + _ORACLE + ["read-attribute-upgrade.cue", "testdata/v2-privacy-sensitivity/model.yaml"]),
}

def alternate_profile_tests():
    _profile_setting(name = "scenario_artifact_profile", build_setting_default = "")
    for profile in ["all-off", "no-rego"]:
        slug = profile.replace("-", "_")
        native.config_setting(
            name = "scenario_" + slug,
            flag_values = {_SETTING: profile},
            visibility = ["//visibility:public"],
        )
        _copy_profile(name = "weaver_scenario_" + slug, candidate = "//:weaver", profile = profile)
    members = []
    for slug, (profile, packages, paths) in _CASES.items():
        target = slug.replace("-", "_") + "_test"
        scenario(
            name = target,
            script = "//cue-native:test-" + slug + ".sh",
            fixtures = [p if p.startswith("//") else "//cue-native:" + p for p in depset(paths).to_list()],
            parity = True,
            git_archive = _PACKAGES if packages else "",
            git_commit = ":packages.commit.b64" if packages else "",
            git_fixture_kind = "packages" if packages else "",
            alternate_profile = profile,
        )
        members.append(":" + target)
    native.test_suite(name = "alternate_profile_regressions", tests = members, tags = ["manual"])
