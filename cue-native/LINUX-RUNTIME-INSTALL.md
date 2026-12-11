# Offline Linux runtime installation

The optional installer puts a trusted CUE-capable Weaver executable and the
official CUE v0.17.1 release in one relocatable directory. It does not build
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
  --cue-archive /path/to/cue_v0.17.1_linux_amd64.tar.gz \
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
  --cue-archive /path/to/cue_v0.17.1_linux_amd64.tar.gz
```

The check installs offline, moves the complete directory, invokes the user-facing
launcher both by PATH and by explicit path, publishes and decodes a real CUE
registry, and checks that an incomplete install refuses instead of using the
ambient PATH. It is not a Docker, musl, package-manager, or cross-target release
qualification.
