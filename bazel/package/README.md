# Bazel packaging candidates

The GNU Linux relocatable Weaver/CUE pair is a separate distribution from
the existing standalone upstream release archives. Build it for the
matching native host:

```sh
./bazelw build -c opt --output_groups=+checksum //bazel/package:linux_amd64
./bazelw test //bazel/package:linux_amd64_test
```

On GNU Linux arm64 use `//bazel/package:linux_arm64`. Both binaries,
licenses, launcher, and integrity receipt are staged from declared inputs;
the CUE archive is pinned to 0.18.0. Move the entire extracted directory.
The launcher looks for bundled CUE before it executes Weaver. The GNU
smoke checks exact integer preservation in a CUE-backed registry package
and that removing the runtime refuses before output. The checksum and
receipt are not signatures.

`linux_amd64_paired` and `linux_amd64_native` are opt-in stats-only
packages, using `--define=weaver_rust_profile=paired` and
`--define=weaver_rust_profile=paired-native` respectively. The installer
probe validates the designated role before staging.

## Static and OCI candidates

Each target has a musl constraint (`linux_<arch>_musl`) and manual product
archive (`linux_<arch>_static`) and OCI layout (`linux_<arch>_oci`) labels
for amd64 and arm64. The installer verifies that both ELF executables have
the correct machine and no interpreter or required shared libraries.
`rules_rust` 0.75 lacks crate-universe selectors for
`aarch64-unknown-linux-musl` and `x86_64-unknown-linux-musl`; adding them to
the existing module declaration breaks even GNU analysis. Keep them out
until a qualified rule/toolchain supports both Rust and C/C++ musl.
These product targets are not included in default qualification.

The OCI layout is an offline shell-free single-platform image with numeric
nonroot user and the paired static binaries. It contains no base OS or CA
trust store and is not a replacement for the existing Alpine image. Run
both stock-only controls without a product musl compiler:

```sh
./bazelw test //bazel/package:linux_amd64_static_stock_test //bazel/package:linux_amd64_oci_stock_test
```

The stock controls test archive structure and integrity, not CUE workflows
with a Bazel-built Weaver or execution in a container runtime.

## Desktop standalone release candidates

On matching native builders use `-c opt --output_groups=+checksum` and the
default Weaver profile with these labels:

- `//bazel/package:macos_arm64_release_archive`
- `//bazel/package:macos_amd64_release_archive`
- `//bazel/package:windows_amd64_release_archive`

The names and member layouts match [upstream v0.29.0](https://github.com/open-telemetry/weaver/releases/tag/v0.29.0):
macOS `.tar.xz` with a `weaver-<target>/` root and executable `weaver`;
Windows `.zip` with root-level `weaver.exe`; all three include README,
LICENSE and CHANGELOG. A wrong Mach-O or PE architecture is rejected before
output. Native desktop compilation and installs are not qualified; these
candidates do not bundle CUE or change the release workflow.

## Installer and publishing acceptance

1. Preserve `weaver-installer.sh`, platform map, `WEAVER_DOWNLOAD_URL`
   override, and `${CARGO_HOME:-$HOME/.cargo}/bin` behavior. Recompute its
   embedded checksums from the complete new asset set, including four
   standalone Linux archives not supplied by the optional Weaver/CUE pairs.
   Verify default/custom install and bad-hash refusal on both Macs.
2. Preserve `weaver-installer.ps1`, `Expand-Archive` flat ZIP handling,
   destination/PATH behavior and existing x64 fallback on Windows arm64.
   Test clean/custom installs on Windows. A new checksum requirement needs
   compatibility review; the released PowerShell installer lacks one.
3. Preserve `wix/main.wxs`, desktop MSI filename, upgrade GUID, existing
   per-machine install and optional system PATH feature. Add an explicitly
   pinned Windows-exec WiX compiler/linker and UI extension compatible with
   the existing v3 XML (or separately qualify a source migration). Stage
   Bazel's `weaver.exe` as `CargoTargetBinDir`, set product version, build
   x64 and link `WixUIExtension` without Cargo. Test install, existing
   version upgrade, downgrade refusal, uninstall and PATH cleanup.
4. Assemble global checksums, exact version/platform manifest and installer
   artifacts from per-target outputs, test both ordinary and CUE-backed
   workflows with CUE 0.18.0 on PATH, and retain existing publishing,
   attestation and deployment controls. Keep cargo-dist release until this
   matrix is verified on native hosts.
