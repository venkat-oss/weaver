# Weaver release qualification design

Seed: Weaver b31ac5b, historical stock 0.29.0 (6a5ce735), official packages
40f160908195fe8042daeaddfdc6e7e2036aa986. A CUE flag bypass is not removal.

Run three lanes: pinned stock, same-candidate retained legacy, CUE.
Bind binary digest and lockfile to tested source/features/target/CUE version.
Replay original fixture data through native source loading, never substitute
a stock-resolved output for native resolution. Scoped subsets, stock-only
tests, and intentionally retired modes are separately classified, never
counted as parity. After cutover replay retained default workflows with no
opt-in. Compare statuses and streams, full artifact file sets and hashes,
structured output/provenance, no-write or no-change behavior; assert nonempty
expected comparisons. Normalize only named inherent nondeterminism (port,
timestamp, relocated root, catalog indices with verified owner/readback).
Record explicit contract decisions for accepted divergences (e.g. generated
current deprecation schema, checked against same-binary legacy mode).
Never drop a valid legacy case from the denominator.

| ID | Reusable acceptance seed and unresolved full gate |
|---|---|
| AUTHOR | tests/v2_forge, v2_forge_dep, resolver data registry-test-v2-1-everything through -5-published, -3-extends, -10-prefix-refs. Original V1/V2/mixed/multifile ingress, exact authored/absent/defaulted values, conflicting/invalid inputs, independent stock wire readback, repeated native import round trip. |
| GRAPH | Resolver data compatible-version-conflict{,-published}, diamond-{conflict,resolved-test}, circular-registry-test, entity-assoc-imports, entity-identity-inheritance, registry-test-dep-exclusion, transitive-provenance. Complete native mixed provider graph, observed manifest vs selected wire edges, every defining/selected owner and ordered warnings, named versus wildcard; reject unavailable/cyclic/conflicting input without artifacts. |
| PACKAGE | tests/package/valid_registry, tests/published_v2_registry. Both files and links/readback, existing/conflicting destination, failed writes, policy rejection no new/truncated artifacts, mixed metadata/refinements/precision and owners. |
| POLICY | Exact official 38 cases: 10 compatibility, 2 entity associations, 13 naming, 13 stability; upstream tests/v2_check_{baseline,before_resolution,entities}. Match stage order, rule identity, typed context, severity, exit, filters, diagnostics and no artifacts on failure. The two associations cases have empty findings; add an association violation control. Qualify local/archive/custom policies, coverage, timeout and invalid input; explicit external Rego contract required. |
| DOC | Full official locked nine generation and four snippet trees, cross-surface bytes and rerun no-change, dry-run/error before first write. Use tests/registry_generate.rs to qualify actual custom Jinja target, params/acronym/text precedence, jq modules from package AND TOML, invalid module, evaluator when/filter; explicit retirement/migration decisions, not silently skipping old valid templates. |
| VIEW | tests/{registry_stats,registry_resolve,registry_search,registry_diff}.rs, tests/{diff,v2_forge_dep}; compare dependency-backed counts and detailed group/refinement/deprecation differences, supported formats, lineage/future and old custom formats, schema against current contract with explicit intentional deltas. |
| LIVE | tests/registry_live_check.rs, tests/live_check_{v2,coverage}, tests/registry_emit.rs; loopback OTLP gRPC AND HTTP, stdin/file, log/span/metric/resource, exact typed values, samples/orders/stats/delivery/threshold/exit, filters; CEL startup/sample failures, builtin/custom advice, preprocessors and data archives. Infer proposal vs default YAML, empty/mixed/invalid input and writes, no clobber. No real endpoints or deployments. |
| API | tests/serve_ui.rs and test-{serve-cli,mcp-cli}.sh; exact HTTP statuses, content types, lookup/search/stats/schema/OpenAPI, loopback/CORS, jq route explicit semantics; MCP message framing, tool list, errors, live checking and registry switch or explicit replacement/refusal, no engine fallback. |
| HOST | tests/completion_check.rs, test-diagnostic-{ansi,json}.sh + help/config snapshots; CLI/TOML/env effective defaults, complex ANSI/custom formats/init assets and stdout/stderr, generated completion and help, explicitly tested retired flags. |
| EVOLVE | test-{evolution,evolution-unmapped,histogram-evolution,int-gauge-evolution}.sh + cohort; separate new typed invariant acceptance, not stock parity. Actual round trip both widths, one-way/partial cases, losslessness, post-rollout evidence versus world completeness. |
| REACH | Locked release artifact inverse graph independently for MiniJinja, jaq_core, Regorus under default and every retained opt-in. Save target/config/digests. Exercise default no-engine artifact through all retained gates; document intentionally retained optional features separately. Cargo.lock presence, code grep and PATH stubs alone do not prove embedded engines absent. |

Case manifest fields: case ID/family/source pin/tree digest, original or
derived scope, workflow, lane, argv/env/CWD, output type/exit/no-write contract,
exact named normalizer and expected assertion count, status/skip reason and
raw evidence digests, approved divergence ID. Gate zero unexpected skips,
scope reductions or missing rows; count each case once, not every success line.

## Executed policy pilot

Archived locked source, unset UPDATE_EXPECTED, ran official stock script:
38 starts, 36 JSON comparisons, two expected model rejections, zero skips or
failures. Official runner filters/sorts findings and does not check policy
invocation exit. Independent read-only capture-policy.py explicitly recorded
statuses and raw streams: 31 denies exit 1, five passes exit 0, two model
rejections exit 1. 98 observed findings = 49 compatibility, 39 naming,
10 stability; two superseded model-error fixtures explain checked-in 100.
Also ran same direct capture on a snapshot of the available current legacy
binary SHA256 80b33aaad979c436f6979d161d51806bde64498eb05016cd5c6b7cd26ccf5b50:
exact statuses and raw stdout/stderr digests for all 38 matched stock.
This tests legacy parity only, not native, and identifies the current binary
by digest rather than claiming it tied to a Git source SHA.

`qualify-official-policy.py` now locks the exact fixture IDs and records raw
streams and outcomes per lane. See `testdata/official-policy/README.md`.
`--require-native` deliberately fails until the complete corpus is mapped.
The native lane verifies mapped compatibility, naming, and stability
cases as well as the two typed entity-association cases. The association
rows qualify the shared resolver rather than duplicate the legacy
string-only policy. Their negative control rejects an unresolved nested leaf
before creating or replacing package files. The two locked missing-rename
cases likewise match the stock resolver-stage refusal with policy disabled,
with unchanged preexisting package files. Stock warning streams are kept
separately from finding parity.
The untouched duplicate enum member ID case has two independent checks.
The authored enum checker reproduces both stock finding payloads from the
original YAML without asserting identical diagnostics or execution stages.
Strict import and canonical check and package reject the duplicate even
with policies disabled; a unique-ID control preserves both members. See
`test-official-enum-id-boundary.sh`. Report the authored finding match and
the strict refusal separately, and require both with `--require-native
--require-enum-boundary-evidence` and the same executable supplied for
`--current-legacy` and `--native`. The official policy gate is distinct
from compatibility with arbitrary registries, policies and templates.
The canonical attribute-level contract retains explained requirements.
Stability exempts both opt-in forms; the pinned compatibility rule distinguishes
the literal form from explained opt-in. A row counts only
after the candidate CLI matches every finding field with verified
policy-origin normalization, independently of the stock/legacy diagnostic
envelopes. The direct CUE projection lane is useful for testing without a
candidate binary but never credits a native row. Other scoped comparisons
are separate evidence, not a substitute for an original corpus row. Do not let
unported external-language checkers or custom templates silently become green.

## Engine reachability evidence

Run `cue-native/qualify-engine-reachability.py` from a clean tested checkout.
It checks the target's locked normal/build dependency graph for the default,
no-jq, no-Jinja/no-jq, no-Regorus, and all-three-off CLI profiles. The JSON
binds the observed packages and exact feature sets to a checkout revision
and dirty flag, Cargo.lock digest, toolchain, and target. The gate deliberately
requires the three engines to remain reachable in the current default
profile. Change that expectation only with a separate, tested cutover.
The restricted executable omits the bundled legacy diff and live-check
Jinja bytes and the bundled semantic-convention Rego policy. The profile
qualifiers check full asset bytes in the default and restricted binaries,
preserve the default behavior against stock, and test refusal or structured
output at the actual CLI. Removing bytes is not default engine retirement.
This is dependency evidence; each profile's supported entry points still
need separate executable evidence.

For the checked-in shell scenarios, run `cue-native/qualify-shell-scenarios.py`
with the built candidate, locked stock binary, CUE, and packages checkout.
It requires both pinned tool versions, reruns all executable scenarios
without inherited projection-only flags, explicitly enables the native
diamond test, and tests with a fresh checkout of the locked package tree.
It records per-test output, exit status, and input/output digests in a new
evidence directory. It binds the Git revision, status, tracked diff, and visible
untracked contents, so a change can invalidate a receipt even if the Git
status letters are unchanged. Ignored build output is not part of that
digest; each executable is hashed independently. It records a result for
every scenario even if one fails or exceeds its time budget. The default
budget is 300 seconds per scenario. A timeout terminates the scenario and
its process group, then records the failure and the captured output. This
is a regression suite, not an override of the full release gates above.

The shell runner separates the largest Markdown scenarios from the concurrent
pool and records their exact names in the receipt. An additional known scenario
can use `--exclusive-scenario NAME`. Run profile scenarios outside the shell
runner's lifetime so they do not compete with the exclusive scenarios.

Supply `--semconv-v140 /path/to/semantic-conventions` for qualification that
includes the external authoring lanes. The runner uses a clean local copy of
the locked v1.40.0 tree, without fetching or trusting working-tree differences.
Its revision and tree are recorded; fixture drift invalidates the receipt.
A receipt without that external tree cannot establish downstream parity.

For the complete external V1 denominator, run
`cue-native/qualify-downstream-v1.py SEMCONV EVIDENCE --stock STOCK --candidate DEFAULT`.
It archives all 244 files from the locked model tree and compares actual
stock and candidate legacy V1/V2 outputs using an identical relative model
path. V1 resolves 888 groups; both executables reject the V2 conversion of
this input with the same diagnostic. That joint refusal is not native
success, and the whole-tree receipt explicitly does not claim CUE parity.
Pass `--cue CUE` to attempt native ingress on all 242 original YAML
definitions, including both `.yml` files, in stable relative-path order.
This keeps the exact input paths and raw native streams in the receipt.
Typed refusal must produce no CUE output; timeout, process failure, or
unrelated errors are not accepted as valid refusal. Even successful ingress
is only a first stage, not whole-tree publication or runtime parity.

`test-locked-stock-graph.sh` records pristine stock package behavior and
exact same-candidate legacy graph output. It verifies owner readback from
the selected closure, authored direct edge order, and negative artifact
behavior. The staged CUE graph test consumes independent package headers
and verifies the original and selected graph closures; it does not yet
bind dependency symbols to canonical payloads through the production
CLI. Keep those results separate.

`qualify-distribution-runtime.py` verifies an explicitly pinned host
Weaver/CUE pair after staging the binaries in a clean runtime environment.
It tests publishing with CUE, pre-artifact refusal without CUE, and
pre-artifact refusal with a deliberately incompatible sentinel. It does
not claim installer, container image, other architecture, or historical
CUE-version compatibility.
Pass `--linux-target amd64|arm64 --cue-archive ARCHIVE` to additionally bind
both exact ELF machine identifiers and the extracted CUE binary to its
published, target-specific archive digest. Matching a platform label or
the archive checksum alone is not architecture or executable evidence.
