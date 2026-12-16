# SPDX-License-Identifier: Apache-2.0

"""Pinned external tools and read-only test inputs for Weaver."""

_CUE_VERSION = "0.18.0"
_CUE_RELEASE = "https://github.com/cue-lang/cue/releases/download/v{version}/".format(version = _CUE_VERSION)
# Publisher-provided asset digests:
# https://api.github.com/repos/cue-lang/cue/releases/tags/v0.18.0
_CUE_ARCHIVES = {
    "darwin_amd64": "d122cb6717bc6b80240882a3a85ae5d364e5483e57829c185d58214bd93206e9",
    "darwin_arm64": "9f8959a8a8bee82db08facd890b138f285c0b850b8b18125086761c0fded58a5",
    "linux_amd64": "6f763cc20c42174344fbead70737714d63a50c3fa7ec71179e67974c4f9c5f81",
    "linux_arm64": "20b99a70821f358413318d80c956d36214aa98f61307af19130d31c3490b8451",
    "windows_amd64": "c2b17fc673b1395704cf4db657327c5f9da831edab5164531ec315ba05bb95b4",
    "windows_arm64": "77e3ec0cb46bfbbf76967bd1bbdb94769084ddf489d77504f0c6a26e51d5ac82",
}

_WEAVER_STOCK_VERSION = "0.29.0"
_WEAVER_STOCK_PLATFORM = "weaver-x86_64-unknown-linux-musl"
_WEAVER_STOCK_SHA256 = "3c1a62af71b7d5cd7285d1504a28eddbaa6e233a91632a7a4f786f7fe44c37e2"

# Keep these revision pins aligned to cue-native/qualify-shell-scenarios.py.
# The SHA-256 values are of codeload's gzip archives, not a local git archive.
_WEAVER_PACKAGES_REVISION = "40f160908195fe8042daeaddfdc6e7e2036aa986"
_WEAVER_PACKAGES_SHA256 = "7aa164e63a8386ce6b3d8a2a0b27f8cdf55a44f1913eb7604c82b0fec1b08344"
_SEMCONV_V140_REVISION = "7fe537301d17919af7d7eb65b32e9be35da2c497"
_SEMCONV_V140_SHA256 = "1e39bc2193457f918467ec02c2331a074607112ad8bda7b65304107a978f8478"

def _asset_impl(repository_ctx):
    asset = repository_ctx.attr
    repository_ctx.download(
        url = asset.url,
        output = asset.filename,
        sha256 = asset.sha256,
    )
    build = """package(default_visibility = ["//visibility:public"])
filegroup(name = "archive", srcs = [{filename}])
""".format(filename = repr(asset.filename))
    if asset.binary:
        repository_ctx.extract(asset.filename, output = "unpacked")
        executable = "unpacked/" + asset.binary
        if not repository_ctx.path(executable).exists:
            fail("Pinned asset {asset} does not contain {binary}".format(
                asset = asset.filename,
                binary = asset.binary,
            ))
        build += """exports_files([{executable}])
alias(name = {name}, actual = {executable})
""".format(executable = repr(executable), name = repr(asset.binary_target))
    repository_ctx.file("BUILD.bazel", build)
    return repository_ctx.repo_metadata(reproducible = True)

_asset = repository_rule(
    implementation = _asset_impl,
    attrs = {
        "binary": attr.string(),
        "binary_target": attr.string(),
        "filename": attr.string(mandatory = True),
        "sha256": attr.string(mandatory = True),
        "url": attr.string(mandatory = True),
    },
)

def _cue_asset(name, platform, expose_executable = False):
    windows = platform.startswith("windows_")
    filename = "cue_v{version}_{platform}{extension}".format(
        version = _CUE_VERSION,
        platform = platform,
        extension = ".zip" if windows else ".tar.gz",
    )
    _asset(
        name = name,
        filename = filename,
        url = _CUE_RELEASE + filename,
        sha256 = _CUE_ARCHIVES[platform],
        binary = ("cue.exe" if windows else "cue") if expose_executable else "",
        binary_target = "cue" if expose_executable else "",
    )

def _tool_host(os):
    name = os.name.lower()
    if "linux" in name:
        platform_os = "linux"
    elif name in ["mac os x", "darwin", "macos"]:
        platform_os = "darwin"
    elif name.startswith("windows"):
        platform_os = "windows"
    else:
        fail("No pinned CUE runtime for host OS: " + os.name)

    arch = os.arch.lower()
    if arch in ["aarch64", "arm64"]:
        platform_arch = "arm64"
    elif arch in ["amd64", "x86_64", "x64"]:
        platform_arch = "amd64"
    else:
        fail("No pinned CUE runtime for host architecture: " + os.arch)
    return platform_os + "_" + platform_arch

def _tools_impl(module_ctx):
    for platform in sorted(_CUE_ARCHIVES):
        _cue_asset("cue_" + platform, platform)
    _cue_asset("cue_runtime", _tool_host(module_ctx.os), expose_executable = True)

    filename = _WEAVER_STOCK_PLATFORM + ".tar.xz"
    _asset(
        name = "weaver_stock",
        filename = filename,
        url = "https://github.com/open-telemetry/weaver/releases/download/v{version}/{filename}".format(
            version = _WEAVER_STOCK_VERSION,
            filename = filename,
        ),
        sha256 = _WEAVER_STOCK_SHA256,
        binary = _WEAVER_STOCK_PLATFORM + "/weaver",
        binary_target = "weaver",
    )
    _asset(
        name = "weaver_packages",
        filename = "weaver-packages.tar.gz",
        url = "https://codeload.github.com/open-telemetry/opentelemetry-weaver-packages/tar.gz/" + _WEAVER_PACKAGES_REVISION,
        sha256 = _WEAVER_PACKAGES_SHA256,
    )
    _asset(
        name = "semconv_v140",
        filename = "semconv-v1.40.tar.gz",
        url = "https://codeload.github.com/open-telemetry/semantic-conventions/tar.gz/" + _SEMCONV_V140_REVISION,
        sha256 = _SEMCONV_V140_SHA256,
    )
    return module_ctx.extension_metadata(reproducible = True)

tools = module_extension(
    implementation = _tools_impl,
    os_dependent = True,
    arch_dependent = True,
)
