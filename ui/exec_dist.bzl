# SPDX-License-Identifier: Apache-2.0
"""Build Vite tools for the worker and materialize their UI for Rust embedding."""

load("@bazel_lib//lib:copy_directory.bzl", "copy_directory_bin_action")

_COPY_DIRECTORY = Label("@bazel_lib//lib:copy_directory_toolchain_type")

def _exec_dist_impl(ctx):
    # rules_rust expects tree inputs to reside in its target output root.
    # Copy the already built tree without transforming any asset names or bytes.
    output = ctx.actions.declare_directory("embed_dist")
    copy_directory_bin_action(
        ctx,
        src = ctx.file.source,
        dst = output,
        copy_directory_bin = ctx.toolchains[_COPY_DIRECTORY].copy_directory_info.bin,
        hardlink = "off",
    )
    return [DefaultInfo(files = depset([output]), runfiles = ctx.runfiles([output]))]

exec_dist = rule(
    implementation = _exec_dist_impl,
    attrs = {
        # Native Node add-ons must match the execution worker, not the Rust target.
        "source": attr.label(allow_single_file = True, cfg = "exec", mandatory = True),
    },
    toolchains = [_COPY_DIRECTORY],
)
