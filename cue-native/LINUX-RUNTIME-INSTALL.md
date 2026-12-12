# Offline Linux runtime installation

The optional installer puts a trusted CUE-capable Weaver executable and the
official CUE v0.18.0 release in one relocatable directory. It does not build
Weaver, fetch artifacts, modify the system PATH, or change Weaver's default
features. Use Python 3.11+ on a native Linux amd64 or arm64 host with a compatible
Weaver binary. The destination parent must already exist and support Linux
no-replace atomic rename. Use a directory you control; don't install into an
untrusted writable parent.

```sh
cue-native/install-linux-runtime.py \
  --target amd64 \
  --weaver /path/to/cue-capable/weaver \
  --weaver-sha256 "$TRUSTED_BUILD_SHA256" \
  --cue-archive /path/to/cue_v0.18.0_linux_amd64.tar.gz \
  "$HOME/.local/weaver-cue"

"$HOME/.local/weaver-cue/weaver" --version
"$HOME/.local/weaver-cue/weaver" registry package --v2 --skip-policies \
  --cue-file ./registry.cue --resolved-registry-uri resolved.yaml -o ./package
```

Use the candidate SHA-256 from a trusted build record, not a digest supplied
alongside an untrusted executable. The installer binds CUE to its target's
hardcoded publisher archive hash; it checks both ELF machine IDs but cannot
tell if Weaver has the right features or libc dependencies. The installation
receipt records hashes without claiming a signature or runtime attestation.

Invoke the launcher through its installed path or add the installed directory to
PATH. Move the whole directory together; an external symlink to only the
launcher is unsupported. The launcher puts the paired CUE executable first on
PATH and refuses to run if either paired binary is missing or nonexecutable.
It does not check hashes on every invocation and is not a sandbox. A failed or
concurrent installation never replaces an existing file, symlink, or directory.
For updates, install into a new directory and select that launcher.

Run the standalone qualification against the exact candidate you're shipping:

```sh
cue-native/qualify-installed-linux-runtime.py \
  --candidate /path/to/cue-capable/weaver \
  --candidate-sha256 "$TRUSTED_BUILD_SHA256" \
  --cue-archive /path/to/cue_v0.18.0_linux_amd64.tar.gz
```

The check installs offline, moves the complete directory, invokes the user-facing
launcher both by PATH and by explicit path, publishes and decodes a real CUE
registry, and checks that an incomplete install refuses instead of using the
ambient PATH. It is not a Docker, musl, package-manager, or cross-target release
qualification.

## Stage a static musl build for a declared Linux target

A Linux build host can prepare the same relocatable directory layout for
`linux/amd64` or `linux/arm64` without executing Weaver or CUE. Supply a trusted
Weaver ELF built for the intended musl target, its SHA-256, and the license
shipped with it. Use the matching pinned publisher CUE archive:

```sh
cue-native/install-linux-runtime.py --stage-static-musl --target amd64 \
  --weaver build/weaver-x86_64-unknown-linux-musl \
  --weaver-sha256 "$TRUSTED_WEAVER_SHA256" --weaver-license LICENSE \
  --cue-archive cue_v0.18.0_linux_amd64.tar.gz ./weaver-static-amd64
```

The stager checks both ELF machines and rejects a program interpreter or a
`DT_NEEDED` entry, including in a position-independent executable. Target
selection does not use the build host CPU. These structural checks do not
identify the libc used at compile time or establish runtime compatibility;
the trusted build record must establish musl provenance. The resulting
directory includes both project licenses and their digests in its receipt.
Publication remains atomic and refuses an existing destination.

For the pinned stock amd64 structural control, select the existing v0.29.0
musl distribution archive, the matching CUE archive, and an actual
dynamically linked amd64 GNU executable:

```sh
cue-native/qualify-staged-static-runtime.py \
  --stock-archive weaver-x86_64-unknown-linux-musl.tar.xz \
  --cue-archive cue_v0.18.0_linux_amd64.tar.gz --gnu-elf /usr/bin/true
```

The control stages the exact stock and publisher bytes, checks licenses and
receipt, and tests denial of dynamic, wrong-machine, and corrupted artifacts
without creating or altering a destination. This does not qualify a
CUE-capable musl Weaver binary, Docker, or arm64 execution.

## Opt-in pre-staged container recipe

`cue-native/Containerfile.staged` consumes the complete staged pair as its
build context. Keep the recipe outside that context. Select the platform
from the stage receipt, not the builder's architecture. Supply
`WEAVER_LOCAL_BASE` explicitly as the immutable reference for a locally
preloaded, trusted base for that platform; it must provide `/bin/sh`.
Verify the loaded base identity and OS/architecture before building. Use an
isolated offline builder and refuse missing local inputs rather than pulling.
Disabling networking for build steps alone does not prevent the builder from
resolving a missing base from the network. The recipe has no package
installation, remote frontend, or target execution during image construction.

Use only the six staged files as input: the launcher, receipt, two executables,
and their two licenses. Their digests must still match the stage receipt; do
not use a writable shared context after verification. The launcher runs as
65532:65532 and the installed pair is root-owned. Use a writable `/tmp` tmpfs
and a separately mounted output directory writable by that UID when running
with a read-only root. A bare scratch image does not provide the launcher's
shell. This recipe is not the default Dockerfile or a qualified release.

A lightweight prerequisite smoke is available on an amd64 Linux host with
the GNU shell and loader paths checked by the script, user/network
namespaces, and bubblewrap. Append `--namespace-smoke` to the stock staging
qualification command above. This runs the staged stock launcher and pinned
CUE as a numeric nonroot user in a minimal read-only root with isolated
network and writable tmpfs. It verifies that the installation is not
writable, CUE emits an exact integer larger than 2^53, and a missing runtime
refuses instead of falling back. This is not an OCI build, Alpine/BusyBox
test, or CUE-backed Weaver package qualification. The latter still needs a
real CUE-capable static candidate and the matching locally imported base.

### Run the actual installed GNU candidate in a restricted namespace

Append `--namespace-smoke` to the **installed** runtime qualifier
(`qualify-installed-linux-runtime.py`) to also run the exact candidate and
its paired CUE in an unprivileged GNU amd64 Linux fixture. This tests more
than the stock static staging smoke: it invokes the installed Weaver
launcher to package a CUE registry, then verifies the resolved registry
URI, metric, required attribute binding, and exact integer above 2^53.
Removing the staged CUE makes the same launcher fail before creating
output. The regular installed checks still run, including denial of
clobbering a previous artifact.

Prerequisites are x86-64 GNU/Linux with the Debian-style loader paths
used by the fixture, a local `/bin/sh`, `readlink`, `unshare` and
`bwrap`, and enabled unprivileged user and network namespaces. This
option does not install anything or require a daemon. It verifies a
distinct network namespace, uses a numeric non-root user, read-only
root and install mounts, and a writable scratch tmpfs. It binds a
single `/dev/null` device, required for Weaver's child-process stdio;
it does not inherit host programs as a fallback.

This is a fixture for a **GNU amd64** binary and its matching host
libraries. It does not qualify OCI images, Alpine, a musl build,
cross-architecture execution, or the linked-engine feature set.
To check a no-Jinja/jaq/Rego build, supply that separately qualified
candidate and its exact digest instead of a default build.

## Opt-in installed CUE stats pilot

On GNU Linux amd64, build with `--features paired-local-v2-stats` and
select `--profile paired-local-v2-stats` when installing the verified pair.
The standard build and standard launcher are unchanged. The pilot launcher
selects the pinned companion for one built-in workflow:

```sh
./installed-pair/weaver --quiet registry stats --v2 -r ./flat-local-registry --format json
```

This is a stdout-only workflow for a flat local V2 directory containing a
manifest and YAML definitions, with no dependencies, policies, source
overrides, matching template target, or unrelated directory entries. The
pilot requires explicit `--quiet` without `--debug`; normal and debug runs
retain the compatibility path and its progress output. Other unsupported
CLI options also take the compatibility path. Once the CUE workflow is selected,
an unsupported source or an unavailable pinned companion returns an error
without a report; it does not retry through compatibility or ambient CUE.
The pilot requires executable memfd support. Its existing explicit CUE
flags still use CUE from PATH; use the standard paired launcher to supply
its companion for those flags. This does not qualify other platforms or
retire compatibility engines.

## Check an existing native-only stats pair before selecting it

For the opt-in `native-local-v2-stats` GNU Linux amd64 install, verify the
installed directory before updating an automation to point at it:

```sh
cue-native/install-linux-runtime.py --verify-native-stats \
  --weaver-sha256 "$TRUSTED_NATIVE_STATS_WEAVER_SHA256" /path/to/native-stats-pair
```

Take the SHA-256 from your independently trusted **native stats** build record,
not from the installed receipt or a compatibility/historical role. The check
uses the fixed launcher and pinned CUE hashes, validates the role and every
installed file, and refuses symlinks, missing or substituted files, and
mismatched receipts. The entire pair can be moved to another physical directory.

The check prints one JSON report on success and no stdout on refusal. It does
not run Weaver or CUE, write files, access a registry, change which launcher is
active, or attest to future contents of a mutable directory. The runtime's
existing sidecar verification still applies when stats is later requested.


Native and legacy-paired stats installs require a same-generation Weaver
binary built for the pinned CUE release. The install probe checks the compiled
evaluator identity before publishing the pair. It does not execute CUE or
read a registry. Older independently pinned Weaver/CUE combinations need an
older matching installer; the new installer will not mix generations.
