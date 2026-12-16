# SPDX-License-Identifier: Apache-2.0
"""Run native Rust tests using physical fixtures and Cargo's package cwd."""

load("@rules_shell//shell:sh_test.bzl", "sh_test")

def _fixture_manifest_impl(ctx):
    manifest = ctx.actions.declare_file(ctx.label.name + ".txt")
    paths = {}
    for fixture in ctx.files.data:
        path = fixture.short_path
        if path.startswith("../") or "\n" in path:
            fail("fixture must have a plain workspace-relative path: " + path)
        paths[path] = None
    ctx.actions.write(manifest, "\n".join(sorted(paths.keys())) + "\n")
    return [DefaultInfo(files = depset([manifest]))]

fixture_manifest = rule(
    implementation = _fixture_manifest_impl,
    attrs = {"data": attr.label_list(allow_files = True)},
)

def crate_test_runner(name, binary, data, manifest, weaver = None, cue = None, semconv_v140 = None, patch_live_semconv_model = False, **kwargs):
    runtime = ["$(rootpath %s)" % label if label else "-" for label in [weaver, cue]]
    archive_arg = ["--semconv-v140", "$(rootpath %s)" % semconv_v140] if semconv_v140 else []
    if patch_live_semconv_model and not semconv_v140:
        fail("live-check fixture patch requires a pinned SemConv archive")
    if patch_live_semconv_model:
        archive_arg.append("--patch-live-semconv-model")
    sh_test(
        name = name,
        srcs = ["//bazel/rust:test_runner.sh"],
        args = ["$(rootpath %s)" % binary, "$(rootpath %s)" % manifest, native.package_name() or "."] + runtime + archive_arg,
        data = [binary, manifest] + data + [label for label in [weaver, cue, semconv_v140] if label],
        **kwargs
    )
