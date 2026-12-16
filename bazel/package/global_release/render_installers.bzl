# SPDX-License-Identifier: Apache-2.0

"""Render cargo-dist's official installer templates as a local Bazel action."""

def _render_impl(ctx):
    shell = ctx.actions.declare_file(ctx.label.name + "/weaver-installer.sh")
    powershell = ctx.actions.declare_file(ctx.label.name + "/weaver-installer.ps1")
    args = ctx.actions.args()
    args.add("--qualified-assets", ctx.file.qualified_assets)
    args.add("--version", ctx.attr.version)
    args.add("--base-url", ctx.attr.base_url)
    args.add("--shell-template", ctx.file._shell)
    args.add("--powershell-template", ctx.file._powershell)
    args.add("--renderer-wheel", ctx.file._engine)
    args.add("--shell-out", shell)
    args.add("--powershell-out", powershell)
    ctx.actions.run(
        executable = ctx.attr._renderer[DefaultInfo].files_to_run,
        inputs = [ctx.file.qualified_assets, ctx.file._shell, ctx.file._powershell, ctx.file._engine],
        outputs = [shell, powershell],
        arguments = [args],
        mnemonic = "WeaverInstallerRendering",
    )
    return [
        DefaultInfo(files = depset([shell, powershell])),
        OutputGroupInfo(shell = depset([shell]), powershell = depset([powershell])),
    ]

_render = rule(
    implementation = _render_impl,
    attrs = {
        "qualified_assets": attr.label(allow_single_file = [".json"], mandatory = True),
        "version": attr.string(mandatory = True),
        "base_url": attr.string(mandatory = True),
        "_shell": attr.label(
            default = Label("@weaver_dist_templates//:cargo-dist/templates/installer/installer.sh.j2"),
            allow_single_file = True,
        ),
        "_powershell": attr.label(
            default = Label("@weaver_dist_templates//:cargo-dist/templates/installer/installer.ps1.j2"),
            allow_single_file = True,
        ),
        "_engine": attr.label(
            default = Label("@weaver_installer_minijinja//file"),
            allow_single_file = [".whl"],
        ),
        "_renderer": attr.label(
            default = Label("//bazel/package/global_release:renderer"),
            executable = True,
            cfg = "exec",
        ),
    },
)

def weaver_installer_scripts(name, qualified_assets, version, base_url):
    """Produce the two independently addressable script inputs to assembly."""
    _render(
        name = name,
        qualified_assets = qualified_assets,
        version = version,
        base_url = base_url,
        exec_compatible_with = ["@platforms//os:linux", "@platforms//cpu:x86_64"],
        tags = ["manual"],
    )
    for kind in ("shell", "powershell"):
        native.filegroup(
            name = name + "_" + kind,
            srcs = [":" + name],
            output_group = kind,
            tags = ["manual"],
        )
