# SPDX-License-Identifier: Apache-2.0

def _outputs(ctx, basename):
    archive = ctx.actions.declare_file(basename)
    checksum = ctx.actions.declare_file(basename + ".sha256")
    return archive, checksum, [
        DefaultInfo(files = depset([archive])),
        OutputGroupInfo(checksum = depset([checksum])),
    ]

def _linux_pair_impl(ctx):
    archive, checksum, providers = _outputs(ctx, ctx.label.name + ".tar.gz")
    args = ctx.actions.args()
    args.add("--installer", ctx.file.installer)
    args.add("--target", ctx.attr.arch)
    args.add("--weaver", ctx.file.weaver)
    args.add("--cue-archive", ctx.file.cue_archive)
    args.add("--weaver-license", ctx.file.license)
    args.add("--profile", ctx.attr.profile)
    if ctx.attr.static_musl:
        args.add("--stage-static-musl")
    args.add("--output", archive)
    args.add("--checksum", checksum)
    ctx.actions.run(
        executable = ctx.attr._packager[DefaultInfo].files_to_run,
        inputs = [ctx.file.installer, ctx.file.weaver, ctx.file.cue_archive, ctx.file.license],
        outputs = [archive, checksum],
        arguments = [args],
        mnemonic = "WeaverLinuxPair",
    )
    return providers

linux_pair = rule(
    implementation = _linux_pair_impl,
    attrs = {
        "arch": attr.string(default = "amd64", values = ["amd64", "arm64"]),
        "cue_archive": attr.label(allow_single_file = [".tar.gz"], mandatory = True),
        "installer": attr.label(allow_single_file = [".py"], mandatory = True),
        "license": attr.label(allow_single_file = True, mandatory = True),
        "profile": attr.string(default = "standard", values = ["standard", "paired-local-v2-stats", "native-local-v2-stats"]),
        "static_musl": attr.bool(),
        "weaver": attr.label(allow_single_file = True, mandatory = True),
        "_packager": attr.label(default = ":pair_tar", executable = True, cfg = "exec"),
    },
)

def _release_archive_impl(ctx):
    windows = ctx.attr.target == "x86_64-pc-windows-msvc"
    archive, checksum, providers = _outputs(ctx, "weaver-" + ctx.attr.target + (".zip" if windows else ".tar.xz"))
    args = ctx.actions.args()
    args.add("--target", ctx.attr.target)
    args.add("--output", archive)
    args.add("--checksum", checksum)
    args.add("--binary", ctx.file.weaver)
    args.add("--readme", ctx.file.readme)
    args.add("--license", ctx.file.license)
    args.add("--changelog", ctx.file.changelog)
    ctx.actions.run(
        executable = ctx.attr._packager[DefaultInfo].files_to_run,
        inputs = [ctx.file.weaver, ctx.file.readme, ctx.file.license, ctx.file.changelog],
        outputs = [archive, checksum],
        arguments = [args],
        mnemonic = "WeaverStandaloneArchive",
    )
    return providers

release_archive = rule(
    implementation = _release_archive_impl,
    attrs = {
        "changelog": attr.label(allow_single_file = True, mandatory = True),
        "license": attr.label(allow_single_file = True, mandatory = True),
        "readme": attr.label(allow_single_file = True, mandatory = True),
        "target": attr.string(mandatory = True, values = [
            "aarch64-apple-darwin",
            "aarch64-unknown-linux-gnu",
            "aarch64-unknown-linux-musl",
            "x86_64-apple-darwin",
            "x86_64-pc-windows-msvc",
            "x86_64-unknown-linux-gnu",
            "x86_64-unknown-linux-musl",
        ]),
        "weaver": attr.label(allow_single_file = True, mandatory = True),
        "_packager": attr.label(default = ":release_archive_tool", executable = True, cfg = "exec"),
    },
)

def _oci_layout_impl(ctx):
    output = ctx.actions.declare_file(ctx.label.name + ".oci.tar")
    args = ctx.actions.args()
    args.add("--pair", ctx.file.pair)
    args.add("--output", output)
    args.add("--arch", ctx.attr.arch)
    ctx.actions.run(
        executable = ctx.attr._packager[DefaultInfo].files_to_run,
        inputs = [ctx.file.pair],
        outputs = [output],
        arguments = [args],
        mnemonic = "WeaverOciLayout",
    )
    return DefaultInfo(files = depset([output]))

oci_layout = rule(
    implementation = _oci_layout_impl,
    attrs = {
        "arch": attr.string(mandatory = True, values = ["amd64", "arm64"]),
        "pair": attr.label(allow_single_file = [".tar.gz"], mandatory = True),
        "_packager": attr.label(default = ":oci_layout_tool", executable = True, cfg = "exec"),
    },
)
