# SPDX-License-Identifier: Apache-2.0

"""Explicitly assemble one local desktop installer-smoke release tree."""

_TARGETS = [
    "aarch64-apple-darwin",
    "aarch64-unknown-linux-gnu",
    "aarch64-unknown-linux-musl",
    "x86_64-apple-darwin",
    "x86_64-pc-windows-msvc",
    "x86_64-unknown-linux-gnu",
    "x86_64-unknown-linux-musl",
]

def _global_release_impl(ctx):
    by_target = {}
    for label, triple in ctx.attr.archives.items():
        if triple not in _TARGETS or triple in by_target:
            fail("unexpected or duplicate release target: " + triple)
        files = label[DefaultInfo].files.to_list()
        if len(files) != 1 or files[0].is_directory:
            fail("each release target must supply exactly one named archive: " + triple)
        by_target[triple] = files[0]
    if len(by_target) != len(_TARGETS):
        fail("the complete seven-target shipping matrix is required")
    output = ctx.actions.declare_directory(ctx.label.name)
    args = ctx.actions.args()
    args.add("--output", output.path)
    args.add("--version", ctx.attr.version)
    args.add("--bazel-output-tree")
    args.add("--source", ctx.file.source_archive)
    input_files = [ctx.file.source_archive]
    for triple in sorted(by_target):
        file = by_target[triple]
        args.add("--archive")
        args.add(triple)
        args.add(file)
        input_files.append(file)
    for name, file in [
        ("shell", ctx.file.shell_installer),
        ("powershell", ctx.file.powershell_installer),
        ("msi", ctx.file.msi_installer),
    ]:
        args.add("--installer")
        args.add(name)
        args.add(file)
        input_files.append(file)
    ctx.actions.run(
        executable = ctx.attr._assembler[DefaultInfo].files_to_run,
        inputs = input_files,
        outputs = [output],
        arguments = [args],
        mnemonic = "WeaverGlobalReleaseAssembly",
    )
    return DefaultInfo(files = depset([output]))

weaver_global_release = rule(
    implementation = _global_release_impl,
    attrs = {
        "archives": attr.label_keyed_string_dict(allow_files = True, mandatory = True),
        "msi_installer": attr.label(allow_single_file = [".msi"], mandatory = True),
        "powershell_installer": attr.label(allow_single_file = [".ps1"], mandatory = True),
        "shell_installer": attr.label(allow_single_file = [".sh"], mandatory = True),
        "source_archive": attr.label(allow_single_file = [".tar.gz"], mandatory = True),
        "version": attr.string(mandatory = True),
        "_assembler": attr.label(
            cfg = "exec",
            default = Label("//bazel/package/global_release:assembler"),
            executable = True,
        ),
    },
)
