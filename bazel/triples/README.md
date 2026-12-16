# Linux libc qualification

A GNU host SDK runs rustc with the target's Rust standard library.
Bazel's pinned musl GCC toolchain supplies binutils and a musl sysroot for C
dependencies and final linking. The Rust toolchain, C/C++ toolchain, and
generated crate selects all use the same libc constraint.

Before merging, regenerate and review `MODULE.bazel.lock` from a fresh
Bazel output base. Verify both old and new target configurations:

| GNU worker | Target | Required evidence |
| --- | --- | --- |
| Linux x64 | Native GNU x64 | Rust and C/C++ select GNU; the existing native build and GNU archive smoke test still pass. |
| Linux x64 | `//bazel/package:linux_amd64_musl` | Rust targets x86_64-unknown-linux-musl; C and assembly use x86_64-linux-musl GCC/sysroot. Build scripts and proc macros still run on the GNU worker. |
| Linux x64 | `//bazel/package:linux_arm64_musl` | Rust targets aarch64-unknown-linux-musl; native dependency actions use aarch64-linux-musl GCC/sysroot. Inspect bytes, do not execute arm64 binaries on x64. |
| Linux arm64 | Native GNU, then `//bazel/package:linux_arm64_musl` | Both toolchains resolve correctly. Run the arm64 artifact and OCI acceptance checks natively. |

Use `aquery` and `--toolchain_resolution_debug` on `//:weaver` and inspect the
ring build-script and Rust link actions. Check the actual `--target` value,
compiler, archive tools, library inputs, and host-versus-target
configuration. Compare generated crate dependency/features against locked
Cargo metadata for each musl triple. A matching platform name is not proof.

Build `//bazel/package:linux_amd64_static` and
`//bazel/package:linux_amd64_oci` with the x64 musl platform. Use the arm64
counterparts with the arm64 musl platform. Check `readelf -hW -lW -dW -VW`
for the expected machine and absence of `INTERP`, `NEEDED`, and `GLIBC_*`
entries. Also reject a GNU dynamic binary or wrong-architecture ELF as
negative package controls. A static ELF check alone does not prove musl.

On each matching Linux worker, run the archives and OCI artifacts without
a host CUE on PATH. Check versions, legacy registry check, and bundled CUE
check/package on the same input. Verify omitting the bundled CUE runtime
causes failure before output. Repeat for each released musl build profile.
