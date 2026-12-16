# Bazel development and release path

Bazel builds Weaver, runs Rust tests, builds the web UI, and packages Weaver
with CUE. Cargo manifests and `Cargo.lock` supply dependency metadata, not
compilation or test execution. Bazel builds the UI from the frozen pnpm graph
and does not reuse a developer's `ui/dist`.

## Start on Linux x64

From a clean checkout with Bash, curl, a SHA-256 utility and the host C/C++
toolchain:

```sh
./bazelw version
./bazelw build //:weaver
./bazelw run //:weaver -- --version
```

The wrapper verifies the pinned Bazel binary. Bzlmod resolves the declared Rust,
Python, Node and CUE tools; the first run needs access to their registries or
a pre-populated Bazel repository cache. Linux and macOS use `./bazelw`; Windows
uses `pwsh -File bazelw.ps1` (PowerShell 7.3+). Wrapper support is not an
assertion that every target is qualified on those platforms.

## Check a change

For the short Linux x64 feedback loop, run:

```sh
./bazelw test //bazel/testing:fast_regressions
```

The suite runs eight local span, metric, entity and event parity scenarios
against the stock and candidate CLIs. Its membership is explicit: it does
not select the full release gate, external-registry tests, or the UI suite.
The first run may download locked dependencies and compile Weaver. Warm
runs may reuse test results. Add `--nocache_test_results` to rerun the tests,
while still reusing build outputs. To see membership without running tests:

```sh
./bazelw query 'tests(//bazel/testing:fast_regressions)'
```

Offline execution needs an already prepared output base and cached Bazel
registry metadata. Use `--nofetch` to prohibit repository fetching; use an
isolated network namespace if you need to verify that a run cannot use the
network. An offline warm run is not an offline bootstrap.

Use these targets for broader checks:

```sh
./bazelw test //bazel/testing:try_both_test
./bazelw test //bazel/testing:parity //bazel/testing:model_regressions
./bazelw test //bazel/testing:git_fixture_regressions //bazel/testing:otel_git_regressions
./bazelw test //bazel/testing:semconv_snapshot_regressions //bazel/testing:packages_snapshot_policy_regressions
./bazelw test //:rust_tests //ui:verification
./bazelw test //bazel/ci:generated_artifacts
```

For the broad historical subset that needs neither a listener nor an
alternate engine binary, run the explicit offline_regressions test suite at
//bazel/testing:offline_regressions. It includes the serial CUE cases and is
not the short daily feedback loop. From a pre-fetched output base, use
--nofetch and --nocache_test_results with outbound networking disabled for
a verified rerun. The separately qualified Docker context check uses the
entire actual Git index:

    ./bazelw test --test_env=WEAVER_SOURCE_ROOT="$PWD" //bazel/testing:docker_build_context_test

That check does not need Docker or a registry. Use a clean or fully staged
source tree, not a hand-picked fixture. Its exact source and negative
controls are checked, but it is intentionally local and noncacheable.

The A/B scenarios are separately cacheable and run stock and candidate on
the same inputs. The model suite tests CUE directly without compiling Weaver.
The Git fixture suites require host Git with SHA-1 repository support. It
uses the same SHA-256-pinned source archives as other scenarios, plus the
original upstream commit objects stored as Base64 to preserve exact bytes.
Each test reconstructs and verifies the original tree and commit in a private
shallow checkout before executing the historical script. No Git fetch, host
checkout, or user Git configuration is used by those tests. An archive that
cannot reproduce the complete tree fails closed. Three larger OTel scenarios
run exclusively with the original release gate’s CUE memory budget and deadline.

When intentionally repinning a Git fixture, update both the existing archive
pin and the commit/tree identities. From a verified checkout of the new pin,
save the original bytes with `git cat-file commit <revision> | base64`.
Do not synthesize a commit or use a signed release tag in place of the commit.

The generated-artifacts suite compares CLI help and eight JSON schemas
without updating the checkout. Build the CLI before updating a snapshot:

```sh
./bazelw build //:weaver
bazel-bin/weaver --quiet markdown-help > docs/usage.md
bazel-bin/weaver --quiet registry json-schema -j weaver-config -o schemas/weaver-config.json
```

`//bazel/ci:rustfmt_product_test` checks first-party Rust product targets,
not full workspace formatting. Playwright's `//ui:e2e_test` is a separate
Linux x64 candidate target, not part of the default candidate suite.

Legacy stays the CLI default; `--cue-file` opts in to CUE. See [Try both
paths](../cue-native/TRY-BOTH.md). Restricted binaries use build configurations
`--define=weaver_rust_profile=all-off`, `paired`, or `paired-native`, not
new Weaver CLI flags.

## Release regression gates

The full release shell and pinned policy tests are optional host-local
qualification targets. Supply local checkout and dependency paths as
documented by the [release test targets](../bazel/testing/BUILD.bazel).

```sh
./bazelw test //bazel/testing:release_shell_test
./bazelw test //bazel/testing:official_policy_test
```

## Package and test the installed artifact

```sh
./bazelw build -c opt //bazel/package:linux_amd64 //bazel/package:linux_amd64_checksum
./bazelw test -c opt //bazel/package:linux_amd64_test
```

The archive and checksum appear in `bazel-bin/bazel/package/`. The smoke test
unpacks the archive and exercises the relocated launcher and bundled CUE.
See [packaging targets](../bazel/package/README.md) for platform limits.

## Cutover status

The [candidate workflow](../.github/workflows/bazel-candidate.yml) is manual
only and does not publish anything. Existing CI and release paths remain
authoritative until full regression, Playwright, installer and image parity
is verified against Bazel-built binaries. Keep using existing checks for
alternate crypto providers, MSRV, coverage and the release-platform matrix.

## Measure regression performance

The full release suite starts real Weaver and CUE processes, sometimes several
times per scenario. The largest cases run alone. The Bazel release gate gives
these serial cases a 3000 MiB Go soft memory budget; parallel cases keep
1500 MiB. The serial budget reduces garbage collection during whole-model
validation without changing fixtures, evaluation, or deadlines. Use a Linux
runner with at least 8 GiB available for the full gate. A cache hit avoids that work but says nothing about scenario execution speed.

Compare the **same scenario names**, source revision, binary profiles, pinned
fixtures, worker limits and host. Capture elapsed time, Bazel's
`--build_event_json_file=<phase>.jsonl`, and any release receipt.

1. **Cold build and test:** use a fresh `--output_base` with no remote or disk
   action cache. Record whether the dependency download cache was prewarmed.
2. **Identical warm rerun:** keep the output base, targets and flags unchanged
   apart from the BEP filename.
3. **Warm forced re-execution:** keep build outputs and rerun with
   `--nocache_test_results`.

Count passes and cache hits from the [Bazel test summaries](https://github.com/bazelbuild/bazel/blob/9.3.2/src/main/java/com/google/devtools/build/lib/buildeventstream/proto/build_event_stream.proto):

```sh
jq -s '[.[] | .testSummary? | select(.)] | {
  targets: length,
  passed: (map(select(.overallStatus == "PASSED")) | length),
  attempts: (map(.totalRunCount // 0) | add // 0),
  cached_attempts: (map(.totalNumCached // 0) | add // 0)
}' phase.jsonl
```

Check exit status and expected target inventory: failures may prevent test
summaries. The host-local release shell is one deliberately uncached Bazel
target. Its receipt, not its BEP target count, attests the 236 scenarios.
The ported subset and a cached rerun cannot measure full-release speed.

### Opt-in alternate-profile scenarios

Run `./bazelw test //bazel/testing:alternate_profile_regressions` explicitly
with the default outer configuration. These nine cases are not part of the
fast suite or wildcard test discovery. They use independently configured
Bazel builds of the canonical `//:weaver` target: all-off (crypto only) and
no-Rego (Jinja and jq retained). The private build-setting transition does
not change the caller's `--define` values. Each configured executable is
copied byte-for-byte to a uniquely named ELF runfile, not wrapped or looked
up on PATH. The runner refuses missing or byte-identical alternate binaries,
sets only the exact historical script's profile variables, and checks the
original completion marker where one exists. Package effects checks both
explicit branches' absent/existing output evidence independently. The
three Packages-backed cases use the existing pinned local snapshot.

### Manual isolated-loopback candidate (not yet qualified)

Run only on an authorized Linux worker with a working Bazel linux-sandbox
network namespace and no egress. The probe is part of each test: it compares
the launcher namespace with its own, checks for loopback-only interfaces and
no usable default route, exchanges bytes through an ephemeral TCP listener,
and verifies a separate closed-port refusal. A sandbox startup failure or a
missing capability marker is **not** a passing run. The localhost gRPC
oracles additionally need HTTP/2-capable curl (including at `/usr/bin/curl`
for the three gauge/counter cases). No host-network fallback.

Materialize the pinned repositories and toolchains separately on the authorized
worker first. Use exact, explicit test labels (manual tests are not wildcard defaults):

```bash
./bazelw test --strategy=TestRunner=linux-sandbox \
  --nosandbox_default_allow_network --sandbox_enable_loopback_device \
  --test_env=WEAVER_LOOPBACK_PARENT_NETNS="$(readlink /proc/self/ns/net)" \
  --nofetch --nocache_test_results --local_test_jobs=1 --test_output=all \
  //bazel/testing:cue_otlp_advice_cli_test \
  //bazel/testing:cue_otlp_context_cli_test \
  //bazel/testing:cue_otlp_cumulative_counter_cli_test \
  //bazel/testing:cue_otlp_format_advice_cli_test \
  //bazel/testing:cue_otlp_gauge_cli_test \
  //bazel/testing:cue_otlp_numeric_gauge_cli_test \
  //bazel/testing:cue_otlp_span_cli_test \
  //bazel/testing:emit_loopback_test //bazel/testing:infer_cli_test \
  //bazel/testing:otlp_http_cli_test //bazel/testing:serve_cli_test
```

Require `WEAVER_ISOLATED_LOOPBACK_READY` in **every** uncached test log in
addition to its passing exit status. This covers default stock and candidate
routes, not any separately invoked profiles or non-default arguments.

### Memory-heavy parity candidates (not yet qualified)

The exact GenAI span fixture is intentionally manual. Run
./bazelw test //bazel/testing:v1_genai_span_extends_test with pre-fetched
inputs, blocked external networking, --nocache_test_results, and a worker
with spare memory for the full exclusive CUE profile. The importer alone
has exceeded 4 GiB RSS in controlled profiling. Keep both the original
600-second outer guard and original script deadlines. A terminated or
timed-out process is not a passing scenario. The separately declared
//bazel/testing:v1_db_helper_sampling_test is also manual after a process
termination under the current worker limits.
