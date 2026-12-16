# Global release assembly candidate

Copy this directory as `bazel/package/global_release/` into a separate
Weaver Bazel candidate, then declare **one** assembly target in the package
containing the collected native artifacts. Its inputs are the seven exact
release archive filenames from `dist-workspace.toml` at
`e7f9cbc03a3275c3fac39dad4b6fa97b796932fe`, separate reviewed shell,
PowerShell and MSI installers, and the existing standalone `source.tar.gz`.
The optional Weaver/CUE Linux pairs do not substitute for the release
archives. Do not link several host-specific providers into one native Bazel
build: build each platform at its native job and import the resulting
artifact files for assembly.

```python
load("//bazel/package/global_release:assemble.bzl", "weaver_global_release")

weaver_global_release(
    name = "staged_release",
    archives = {
        ":weaver-aarch64-apple-darwin.tar.xz": "aarch64-apple-darwin",
        ":weaver-aarch64-unknown-linux-gnu.tar.xz": "aarch64-unknown-linux-gnu",
        ":weaver-aarch64-unknown-linux-musl.tar.xz": "aarch64-unknown-linux-musl",
        ":weaver-x86_64-apple-darwin.tar.xz": "x86_64-apple-darwin",
        ":weaver-x86_64-pc-windows-msvc.zip": "x86_64-pc-windows-msvc",
        ":weaver-x86_64-unknown-linux-gnu.tar.xz": "x86_64-unknown-linux-gnu",
        ":weaver-x86_64-unknown-linux-musl.tar.xz": "x86_64-unknown-linux-musl",
    },
    shell_installer = ":weaver-installer.sh",
    powershell_installer = ":weaver-installer.ps1",
    msi_installer = ":weaver-x86_64-pc-windows-msvc.msi",
    source_archive = ":source.tar.gz",
    version = "0.29.0",
)
```

One Bazel action takes one explicitly associated file per canonical triple.
It refuses extra, missing, duplicate, renamed or escaped associations
before output. It checks the supplied shell installer binds the current
SHA-256 of each archive, not the old release, and checks the scripts'
version and PowerShell ZIP name. This does not qualify the contents of
installer scripts or native executables; their producers remain separate
reviewed dependencies.

The tree contains the nine hashed artifacts (seven platform archives,
source, and MSI), each `.sha256`, the two scripts, the sorted **single**
`sha256.sum`, and `global-dist-manifest.json` for installer smoke only.
Checksum names, GNU format, ordering, and final blank line match
[upstream v0.29.0](https://github.com/open-telemetry/weaver/releases/tag/v0.29.0).
The staged manifest includes the existing smoke contract
(`.announcement_tag`) and content hashes. It is **not** the full cargo-dist
publication `dist-manifest.json` and must not be passed to a release host or
used as signing/attestation evidence.

```sh
./bazelw build //release_inputs:staged_release
./bazelw run //bazel/package/global_release:assembler -- --verify-tree "$PWD/bazel-bin/release_inputs/staged_release"
./bazelw run //bazel/package/global_release:installer_smoke -- "$PWD/bazel-bin/release_inputs/staged_release"
```

For installer smoke, use the matching isolated, disposable native OS with
no release credentials or outbound network. The harness validates the
staged output, serves the one tree on loopback, sets a temporary
`CARGO_HOME`, suppresses PATH changes, and checks the installed version
against `.announcement_tag`. MSI install/upgrade/uninstall, default-profile
and CUE-backed native behavioral qualification, installer rendering,
signing and publication have separate acceptance gates. Do not change
existing release workflows on the strength of this assembly check.
