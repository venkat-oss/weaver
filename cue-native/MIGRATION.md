# Weaver CUE migration acceptance inventory

Source baseline: upstream Weaver `6a5ce735150a86a37f10a0bcb8d96eff82cfed7b`,
with stock Weaver 0.29.0 as the executable oracle. This is a migration in
progress, not a compatibility claim. Partial means the listed CUE path has
tests, but the original implementation is still shipped. Retain host effects
such as process I/O, protocol handling, and network services in Rust; move
their semantic-convention decisions to CUE where they actually consume them.

| Command | Current disposition | Evidence or remaining gate |
| --- | --- | --- |
| `weaver` | Rust host | Keep CLI parsing and configuration plumbing; audit defaults and diagnostics after cutover. |
| `weaver registry` | Rust host | Keep dispatch; remove alternate execution paths only once their workflows have replacements. |
| `weaver registry check` | Partial | CUE v2 check and scoped policy, including span removals and retained stable span compatibility, scoped metric naming, and previously stable metric unit/instrument, non-opt-in binding additions, stable local attribute type changes, and event binding/disappearance/stability checks against a separate CUE baseline. Broader comparisons and policy coverage remain. |
| `weaver registry generate` | Partial | Bounded CUE targets render pinned stock Markdown trees. `multi-upstream` preserves three exact direct owner pins. Local CUE packages support typed optional attribute output, a two-file conditional Markdown contract, a bounded text/acronym projection with explicit parameter precedence, and [grouped local metric output](LOCAL-METRIC-TREE.md). These are separate typed targets; they do not run stock templates. Arbitrary dependency graphs, richer namespace pages, and general template compatibility remain. |
| `weaver registry resolve` | Deprecated; scoped CUE compatibility | Materialized v2 browse/export view for a dependency-free CUE registry, using built-in YAML, JSON, JSONL, or mute. Reports policy failures before writing. The engine-free profile keeps stock structured V1/V2 stdout and files and rejects other formats before registry discovery; it does not discover or invoke templates. Prefer `registry package` for distribution. |
| `weaver registry search` | Deprecated; scoped CUE compatibility | Literal case-sensitive search of sorted unique local attribute keys from the canonical CUE registry. The v1 interactive path remains; dependency catalog and full signal search are out of scope. |
| `weaver registry stats` | Partial | CUE v2 metric, span, and event fixtures across output formats. Engine-free legacy V1/V2 supports built-in JSON, YAML, JSONL, mute, and CUE text rendering over typed compatibility stats. Explicit `--cue-local-directory --v2 -r DIR --format json` instead loads a flat local V2 YAML directory through the shared CUE snapshot. The name-list ordering is normalized for the stock parity test. That route is stdout-only and rejects policy and template overrides; ordinary YAML and arbitrary stats templates are not migrated by it. |
| `weaver registry update-markdown` | Partial | Exact stock span, metric, event, entity, and public attribute-group markers reuse the CUE documentation bodies. The pinned five-marker `snippets` fixture also matches its complete eight-file generated tree; the separate pinned footnotes fixture covers ten markers and 15 unique anchors. Other marker shapes, jq queries, and broad downstream parity remain. |
| `weaver registry json-schema` | Rust schema output | Preserve diagnostic/config/registry schema output and verify it against the new authoritative CUE contract. |
| `weaver registry diff` | Partial | Local v2 JSON and built-in Markdown, ANSI, and ANSI summary reports cover add/remove/deprecation with deterministic ordering. Local public group identities use the same subject projection. Versioned mappings can also check the inverse domain of a declared rollback cohort without attesting to external fences or authorizing deployment rollback. Bounded reversible metric rename batches preserve record identity, order, and decoded payload in both directions. Engine-free ordinary V2 `ansi-stats` and `ansi` use native CUE rendering over the retained typed comparison path. Dependency-backed comparisons, rich group diffs, and custom formats remain. |
| `weaver registry emit` | Partial; Rust transport | Opt-in CUE input reaches the existing SDK. Stock stdout parity covers event, histogram, and span examples. Local gRPC validates exact log attributes and no output on invalid input. Broader transport paths remain. |
| `weaver registry live-check` | Partial; Rust effects | CUE-backed JSON replay covers spans and bounded standalone metric samples, with scoped advice. Namespace shape replay records actual binding lookup per bounded scalar span-event occurrence. Loopback OTLP admits one scalar span per request, optionally with bounded context and naming advice, or a bounded context-free gauge or cumulative counter export with advice disabled. More OTLP shapes, real remote ingress, and custom formats remain. |
| `weaver registry mcp` | Partial; Rust protocol | Local CUE package backs read-only stdio browse/search; registry switching and live checking stay out of this lane. |
| `weaver registry infer` | Partial; Rust sample collection | Explicit CUE output validates the exact inferred proposal before writing, distinct from authoritative definitions. Default YAML is unchanged; wider telemetry shapes remain. |
| `weaver registry package` | Partial | Pinned CUE v2 dependency, signal, override, provenance, and exact published event-parent fixtures. General graphs, other imports, rich attributes, and ordinary default policy selection remain. |
| `weaver registry verify-dependencies` | Scoped CUE readback | Checks named base metric/span payloads from explicit local staged package artifacts; does not resolve missing dependencies or generate a package. |
| `weaver diagnostic` | Partial | Built-in lowercase JSON, GitHub workflow commands, and ANSI for object-valued policy context do not use templates. Non-object ANSI policy context, custom templates, and other formats remain. |
| `weaver diagnostic init` | Rust host, optional legacy assets | Stock and default extract identical legacy assets. The Jinja-free profile omits them and refuses extraction without writing; built-in diagnostics stay available. |
| `weaver completion` | Rust host | Regenerate and verify against the final command surface. |
| `weaver serve` | Partial; Rust HTTP | Opt-in CUE dependency-free snapshot for read-only loopback browse/search and statistics. Fixed schema-URL, sorted event-summary and metric-inventory views are computed from the same snapshot at startup. The jq route is disabled and removed from OpenAPI in this mode; custom and broader workflows remain. |

## Shared model foundation

The official locked policy corpus includes one duplicate enum-ID case.
`registry check --v2 --cue-authoring-enum-file model.yaml` accepts only an
enum-only V2 definition and checks the authored member occurrences. It
does not build or publish a registry. Canonical import, check, and package
still reject non-unique member IDs before writing; the check-only result
allows comparison with stock's two late findings without weakening that
type invariant. External Rego policies and wider default selection are
separate migration work.

In a build without Rego, ordinary `registry check -r DIR` can check a
flat local directory containing one to 32 V2 YAML definition files, an
optional dependency-free V2 manifest, and an optional `registry-policy.cue`.
Files are decoded separately, then resolved as one declaration stream so
cross-file references work and duplicate declarations are still rejected.
The policy must export only a `packagePolicy` object; it cannot supply
registry data. The default legacy build retains its old route. An explicit
`--cue-authoring-policy-file` checks original V2 declaration occurrences before
canonical resolution and any post-resolution policy in either profile. In a
build without Rego, ordinary [local V2 directory packaging](DIRECTORY-PACKAGE.md)
uses the same canonical snapshot and will not overwrite an existing package.
These routes do not replace arbitrary authored Rego, archives, dependency
graphs, or baseline comparisons. The separate [local V1 check](LOCAL-V1-CHECK.md)
is an explicit opt-in with policy skipping and no fallback on unsupported
authorship; default V1 check is unchanged. Explicit V1-directory packaging
reuses the same authoring snapshot with a dependency-free definition manifest;
it rejects unsupported input and won't overwrite an existing package.
Local manifest validation preserves authored null versus absence and issues
the stock missing-format warning from the same immutable snapshot; published
null descriptions remain absent and empty strings remain empty.

Explicit [OTel directory Markdown](OTEL-DIRECTORY-MARKDOWN.md) can consume
original flat local V2 definitions for native generation and snippet
updates. It uses the same canonical snapshot as the typed local check,
rejects legacy template options and directory policy sidecars, and does not
replace arbitrary jq expressions. It retains local loader warnings on success
and stale dry runs, not the full stock diagnostic stream.

Explicit local JSON stats can additionally read a typed authored manifest
`name`. The label stays in the authored input; it is not a schema identity
or a package field. The ordinary native directory check and package lanes
retain their stricter manifest contract. This does not switch ordinary stats
to the CUE loader or change the retained resolver.

[The resolved CUE contract](MODEL.md) is shared by existing native workflows.
Extend it for rich attributes, groups, broader dependency graphs, and
refinements before using those features in downstream commands. Keep telemetry
observations and public schema formats as separate boundary types.

The CUE dependency selection kernel distinguishes observed manifest edges
from the selected wire closure and drives pinned, no-upgrade metric-only
resolution. The staged [mixed relay selector](MIXED-RELAY.md) covers up to
four disjoint event/metric branches (at most two per kind), or two opposite-kind relays sharing one exact dependency-free leaf. It checks selected same-kind rivals and shared-owner consistency. A
separate bounded staged witness admits an unequal-depth two-route shared
leaf for a single metric, optionally with up to two leaf-owned scalar bindings.
The attribute branch reader admits two direct owners with one exact shared
leaf. It records the leaf in the closure without exposing its use-site-only
attributes as root bindings. An explicitly requested direct leaf is admitted only
when its full exported definitions agree with the observed use-site facts from
both branches; direct manifest order remains distinct from the wire closure. General
dependency discovery and graph shapes remain open. The
[staged payload binder](STAGED-DEPENDENCY-PAYLOAD.md) now reads exact metric
and span payloads from independently witnessed original and selected owners.
The bounded local CLI readback loads explicitly supplied files; it does not
fetch dependencies or re-export a production package. Separately, the
[published witness](PUBLISHED-DEPENDENCY-WITNESS.md) checks historical wire
ownership without turning it into an authored manifest edge.
A [scoped offline package proof](STAGED-METRIC-PACKAGE.md) now publishes an
import-only root with one exact transitive metric. It starts from authored
root files, not a stock-generated root package, and stock can consume the
result downstream. The [staged span receipt](STAGED-SPAN-OWNER.md) proves
selected owner, binding order, requirement presence, and the same-ID alias
as independent readback. A [separate span publisher](STAGED-SPAN-PACKAGE.md)
uses that proof for a single authored exact span, even on the tested version
upgrade. A [strict staged metric CLI](STAGED-METRIC-PACKAGE.md)
reuses the same CUE projection. The exact metric and span request lanes
accept an explicit offline [CUE package policy](SPAN-SAMPLING-PRESENCE-POLICY.md)
or explicit policy skipping, but not both. Neither changes default package
discovery or supports arbitrary queries. The
[paired metric-and-span oracle](STAGED-PAIRED-PACKAGE.md) also checks a shared
typed catalog and exact selected owner for one authored diamond, through its
shell or strict host request. A separately qualified span-only graph has two
unequal authored routes to the same independently verified leaf; one offer
without matching evidence is still refused in that lane.
The shared staged snapshot can also validate an event-only exact base offer,
including an owner-qualified same-ID alias. This receipt does not enable an
event publisher or expand the mixed selector.

The [V1 body preview](V1-EVENT-BODY-PREVIEW.md) retains ordered Browser or
GenAI event authoring and points to fields that V2 cannot represent. A
narrower preview allowlist is intentional: the explicit mixed importer and
V1 directory staging can refuse other typed V1 event bodies without being
able to preview them. Retaining the source is not a reverse mapping from V2.
The separate
[RPC metadata migration](RPC-METADATA-EVOLUTION.md) declares a specific
forward-only data mapping. It does not grant rollback or Rust CLI support.

The mixed YAML importer
normalizes supported local V1/V2 attributes, metrics, base spans, named events,
and V1 base entities with local attribute references through the same CUE
type and resolution path as V2. Authentic CICD and OpenShift slices preserve
ordered enum values, authored presence, and roleful entity bindings. A use-site
role takes precedence over an inherited definition role. A V1 base entity with
no effective identifying role becomes a public group with the raw V1 group ID,
including the `entity.` prefix. Attribute names and requirement levels do not
imply identity. `mixedImportDiagnostics` reports the demotion code, group ID,
and input path; this ingest sidecar is not stock's rendered warning or a
catalog provenance field. Use `--with-sources` to retain authored V1 roles
and distinguish omission from explicit authorship. In the scoped definition
of obsoleted, roleless `entity.otel.scope`, the generated public group matches
stock's decoded V2 package; preserving the original entity declaration and
absent-versus-explicit deprecation note requires the authored sidecar.
Wire-only V1 directory publication refuses that conversion. Package readback
alone is not an authored round trip. Associations to demoted groups and
colliding normalized group IDs are rejected, not silently repaired.
This slice does not admit inline entity definitions or V1 entity refinements;
it does not weaken the V2 identity requirement.
The original CICD and error registries plus CICD span definitions package
with equal decoded stock contents in either source order. Removing the
error registry refuses the unresolved bindings. The metric-only annotation
schema preserves authored `code_generation.metric_value_type` of `int`
or `double` as well as the exclusion bit. It does not erase unresolved
entity associations to accept a larger input.
V1 structured attribute deprecations preserve the authored sidecar and
materialize typed notes, including stock defaults. The old text shorthand
which stock converts to `unspecified` is refused rather than coerced into
a different reason. Unmodified Android definitions qualify the attribute path.
Scoped V1 metrics use the same structured note defaults and retain authored
presence, but a dangling rename still cannot publish. Direct [legacy annotation
bindings](LEGACY-DIRECT-ANNOTATIONS.md) replace an explicit use-site map,
including an empty one; omitted maps inherit and V2 keeps its deep merge.
V1 reference-only private attribute groups can supply inherited metric,
span, and event bindings through the same ordered CUE group resolver.
The private group itself is never published; its catalog variants retain
their semantic values even when not referenced by a published signal.
Unmodified CLI/process/error files qualify real private-helper inheritance.
A direct local V1 span extending another span can import as a refinement
with exact parent and child IDs, inherited binding requirements and sampling,
and child-specific names and notes. This covers one edge, unchanged kind,
and no explicit signal requirement. The small case and a derived GenAI
selection (Anthropic, GenAI, and Bedrock) match decoded stock publication,
including private helper inheritance and use-site overrides. Materializing
already typed span rows avoids reevaluating group overlays during publication.
The tested DB SQL/MySQL slice also preserves sampling metadata through
ordered private inheritance without leaking those fields to metrics.
One checked two-edge local example also preserves the immediate parent's
wire identity and overlays without introducing a synthetic base. The complete
GenAI and DB inputs, deeper same-kind spans, and public-to-private extends
remain unqualified. Untouched feature-flag event files exercise authored
release-candidate stability. The [read-only V1 event body preview](V1-EVENT-BODY-PREVIEW.md)
retains the typed authored browser body, reports that V2 cannot represent it,
and does not create or authorize a package. Ordinary import still refuses
the loss instead of dropping the body or inferring a name from a prefix.
For scoped V1 metric, span, and event bindings, an authored brief override
changes the consumer, not the shared attribute definition. The nearest
override wins and unchanged sibling consumers retain their briefs. Untouched
DNS and session fixtures qualify the wire behavior by checking complete
decoded data after resolving physical catalog indices.
Omitted V1 metric, span, and event binding requirements stay absent in
the authored input. The shared binder applies inheritance before materializing
the effective `recommended` default. This is tested against stock on the
scoped mixed-signal case and the untouched SignalR attribute and metric
files that previously exceeded the test budget. The importer now validates
closed source shapes by their authored tags, stages concrete normalized
data, and only then runs canonical resolution. This avoids interleaving
source-type choices with the semantic graph. Whole-tree native compatibility
remains open.
Unsupported legacy constructs fail rather than being dropped. The V2 importer
recognizes the obsolete entity identity `requirement_level` field, but follows
stock's effective semantics: an identity is always required, and the public
wire format does not encode that inert authored field. This is not a lexical
authoring round trip. Typed boolean `annotations.value.unbounded_size` does
retain true, false, or omission in publication and owner-qualified readback.
Typed definition-owned `enum_fallback` also survives the pinned stock attribute
publication and drives its complete Markdown tree. An unknown enum member at
the docs boundary refuses rather than silently choosing a fallback. Stock
can retain such arbitrary annotation data in a package, so this is not a
new whole-registry rejection rule.

## Release gates

See the [release qualification matrix](RELEASE-QUALIFICATION.md) for the
case families and evidence required to track these gates.

1. Keep this inventory aligned with generated CLI help. Give legacy formats,
   external Jinja/Rego packages, and deprecated commands an explicit tested
   behavior before retiring any implementation. Refusing a valid stock setup
   is not parity.
2. Establish a nonempty downstream oracle from the official
   [OpenTelemetry Weaver Packages](https://github.com/open-telemetry/opentelemetry-weaver-packages).
   Pin a revision that passes stock, lock expected files, and forbid regeneration
   during comparison. The template runner can skip cases with no expectations:
   count executed cases and check complete output trees. Verify namespace
   generation, in-place snippets, the full-generation/snippet cross-check, and a
   no-change second run. Add independent naming/compatibility policy cases
   with nonempty expected findings. `qualify-markdown-oracle.sh` has qualified
   the stock Markdown half at packages commit `40f1609` (nine generation
   cases and four snippet cases), and verified a native link projection
   for the cross-registry fixture. The locked cross-registry span pages and in-place
   snippet match stock via the same CUE body in both CLI workflows. The pinned public span-refinement case
   also matches all five native compatibility findings. Full native corpus
   parity and broader policy coverage remain open.
3. Record dependency reachability, lockfile, target, feature flags, CUE runtime
   version, and a clean release build. A CUE flag bypass is not removal.
   Audit MiniJinja, jaq and Regorus individually, including diagnostic and
   compatibility paths. A comparison harness dependency such as jq does not
   imply the CLI ships that engine.
4. Track delivery separately from source tests: local branch, replayable patch,
   final tested commit, and actual authorized fork/push state. Do not use
   GitHub Actions as acceptance evidence.

`./cue-native/audit-surface.sh` checks that every documented command is covered
by this inventory and prints the engines that are still reachable in the
default build dependency graph. A successful inventory check is not a release
gate pass.

## Remaining legacy engine entry points

The default locked CLI build still reaches all three engines. Removing a
bundled use is not the same as removing a dependency.

| Engine | Runtime entry points still to migrate or explicitly retain |
| --- | --- |
| MiniJinja | Forge `TemplateEngine`/output processor: template-backed generation, snippets, custom formatters, non-JSON diagnostics, and public generation-library consumers. |
| jaq | Forge template `filter` and `when`, local/module jq scripts, experimental registry HTTP filter, and explicit custom live-check/MCP advice preprocessing. The bundled default advice data has a typed runtime projection. |
| Regorus | Checker policy stages and baseline comparison; live-check and MCP per-sample advice, including bundled helpers and configured policies. |

Focused pinned-stock oracles cover mixed V1/V2 packaging, ANSI diff detail
and summary, exact versus wildcard event selection, and offline live-check
findings and filters. These qualify behavior to migrate; they do not imply
native parity for those workflows.


### Optional build without the legacy jq evaluator

The default binary still preserves arbitrary jq behavior. Use
`cargo build --locked -p weaver --bin weaver --no-default-features --features crypto-ring,legacy-jinja,legacy-rego`
for a narrower CUE-first binary without the jaq dependency graph. It keeps
built-in structured output and identity templates with no jq modules, but
refuses executable template filters, `when`, configured jq modules, legacy
snippet update, and an explicit jq advice preprocessor. The CUE replacements
remain available. Both HTTP modes omit the jq operation from OpenAPI and
return a JSON 501; the embedded playground can still explain the refusal.
This profile does not remove MiniJinja or Rego, and is not the default or
a claim of parity for arbitrary legacy template packages.

Validate both dependency graphs and runtime entry points with
`WEAVER_NO_JQ_CLI=/absolute/no-jq WEAVER_LEGACY_CLI=/absolute/default cue-native/qualify-no-jq.sh`.
Set `WEAVER` to pinned stock Weaver 0.29.0 for the HTTP parity control.

### Optional build without legacy Jinja or jq

Use `cargo build --locked -p weaver --bin weaver --no-default-features --features crypto-ring,legacy-rego`
to remove both MiniJinja crates as well as the jaq evaluator from the CLI's
build graph. Supported CUE projections and direct JSON, YAML, JSONL, or mute
output don't need the template engine. Choosing a legacy template, including
an override of a built-in format, returns an error instead of silently
falling back to serialization. This is a deliberately narrower profile, not
legacy rendering parity, default retirement, or removal of Rego. A default
build retains legacy templates and jq.

Run `WEAVER_NO_JINJA_CLI=/absolute/no-jinja WEAVER_LEGACY_CLI=/absolute/default cue-native/qualify-no-jinja.sh`
to check the dependency graphs and representative CLI cases.
In this profile, diagnostic formats other than bundled ANSI, JSON and
`gh_workflow_command`, as well as overrides for any of them, fail before a command writes
anything. ANSI handles object-valued context, including nested fields and
arrays. If the context itself is a scalar or array, the restricted profile
uses JSON on the requested stream to preserve the finding.
The built-in GitHub projection preserves stock output, including its empty
ordinary group and mixed policy output repetition. Use JSON for complete,
machine-readable diagnostic evidence.
Run `cue-native/qualify-diagnostic-no-jinja.sh` with the same profile to
check these boundaries.


### Optional build without legacy Rego

The default build still runs legacy registry policies and Rego advice. Build
with `--no-default-features --features crypto-ring,legacy-jinja,legacy-jq` to
exclude only Regorus, or use `--no-default-features --features crypto-ring` to
exclude all three legacy engines. This changes build capabilities, not the
meaning of an enabled policy: unsupported Rego paths must refuse rather
than report an empty set of findings. The shared finding schema remains
available to CUE policy and advice consumers.

Run `WEAVER_NO_REGO_CLI=/absolute/restricted WEAVER_LEGACY_CLI=/absolute/default cue-native/qualify-no-rego.sh`
against separately built executables. The restricted profile refuses required
legacy policy before opening a registry or writing artifacts, and refuses
legacy live advice and its MCP mode before startup. Explicit CUE check,
package, replay, and read-only MCP paths remain available. Full stock policy
and advice parity, all-feature-profile unit coverage, and default engine
retirement are separate gates.

### Local CUE attribute generator

`registry generate --v2 --skip-policies --cue-file MODEL -t DIRECTORY
cue-local-attributes OUTPUT` evaluates a standalone `generator.cue` in a
separate package. It receives sorted, public-to-code-generation local
attribute names from the canonical snapshot and accepts the optional Boolean
`-D generate_public_attributes=false`. That value prohibits any output.
The generator can emit only `attributes.md`, and never replaces an existing
destination. This is not an adapter for arbitrary Jinja or jq packages.

`cue-local-conditional-markdown` uses the same local package boundary.
Its closed output contract requires `always.md`; `readme.md` is required
when `-D gen_readme=true` and disallowed otherwise.

### Scoped composed evolution

`registry diff --cue-evolution-middle-file MIDDLE --cue-evolution-next-map NEXT`
extends the existing CUE batch mapping with one shared intermediate snapshot.
Two compositions are admitted. A conditionally reversible integer gauge
widening can precede a reversible rename of that gauge. Reverse application
traverses the rename first, then checks the old integer domain. A reversible
histogram rename can precede a rollout-only coarsening of that same renamed
histogram. The latter path requires explicit `--cue-evolution-direction forward`
and matching batch direction; reverse intent is refused before opening the
batch. The coarsening checkpoint identifies a recovery point, not an inverse
for observations made after cutover.

Both maps and the exact intermediate pin are checked before processing rows.
An invalid row refuses the entire batch without writing a partial artifact.
This qualifies the supplied payload, not a deployment fence or rollback
authority.

### Scoped metric replay

`registry live-check --v2 --skip-policies --cue-file MODEL
--cue-invalid-metric-format-advice --input-source SAMPLES --input-format json
--format json` checks standalone metrics and scalar attributes. Counter,
up-down counter, and gauge samples may contain 1–32 numeric data points,
with up to 32 scalar attributes and no exemplars per point. It retains
registry-derived matching and native format advice even for unmatched names.
Point attributes also use the shared CUE namespace-shape rule with the actual
binding result for each occurrence. This replay path does not cover OTLP metric
transport, other signal samples, custom matchers, or arbitrary advice.

The separate loopback `--cue-otlp-integer-gauge` lane requires an explicit
`--cue-skip-live-advice` and a single local base gauge. Each request admits one
signed integer point without attributes, exemplars, or resource/scope objects.
The existing Rust protocol decoder preserves exact adjacent nanoseconds and
integers above 2⁵³; omitted and zero start timestamps both omit the observed
field. The separate opt-in `--cue-otlp-numeric-gauge` permits 1–32 points
in that same bare local gauge, with a signed integer or finite IEEE double
per point. One invalid point rejects the entire request before queueing;
the original integer option retains its single-point contract. Admission
and an export response do not attest to durable storage.

`--cue-otlp-cumulative-counter` selects a separate bare local counter
projection with the same loopback and advice restrictions. A request has
one monotonic cumulative OTLP Sum and 1–32 nonnegative integer or finite
IEEE-double points, each with a known start timestamp no later than its end.
Delta, unspecified, and nonmonotonic sums, mixed instrument requests, and
any unsupported point or context reject before queueing. The built-in
streaming JSON uses the stock point/report shape, so cumulative temporality
is validated at admission, not reproduced in the report. No cross-point or
cross-export monotonicity, reset detection, or rate calculation is inferred.

### Scoped native OTLP span reception

Use `registry live-check --v2 --cue-file <registry.cue> --cue-skip-live-advice
--cue-otlp-spans --input-source otlp --input-format json --format json` with
loopback listener addresses and a 1–60 second inactivity timeout. The source
is frozen and validated before binding. Each request must contain exactly one
span and may include a scalar-attribute resource, a schema-only scope, or a
named instrumentation scope with bounded name, version, URL, and scalar
attributes. A request can carry at most 32 attributes across its span,
resource, and scope, and a run admits at most 64
requests. A scope schema URL is observed metadata, not a new registry pin.
Use `--cue-skip-live-advice` or enable one or both span-attribute rules:
`--cue-illegal-namespace-advice` and `--cue-invalid-attribute-format-advice`.
These rules evaluate admitted spans’ attribute keys against the frozen registry;
scope and resource keep their ordinary base checks without these rules.
The queue acknowledgment is not a persistence or checking receipt; accepted
exports are ordered before a terminal event. HTTP is tested by the
`test-cue-otlp-span-cli.sh` and `test-cue-otlp-context-cli.sh` scenarios;
`qualify-cue-otlp-span-grpc.sh` exercises gRPC with HTTP/2 curl. Other native
streaming advice, unnamed explicit scope objects, resource schema URLs and entity
references, dropped context, events, links, and other signals remain outside
this lane.

### Explicit Markdown differences

Stock treats explained opt-in as a JSON fallback in a one-row attribute table
but can fail to sort it against other rows. The CUE renderer preserves the
same literal rationale and sorts the row at the opt-in rank. This is an
explicit difference, not a claim of parity for stock cases that error.

For the pinned footnotes fixture, the explicit
`otelMetricMarkdown.allowDuplicateAnchors` rendering option retains stock
overview slugs. Footnote IDs stay full-signal qualified. By default duplicate
anchors still fail before any output. Naming policy uses exact typed numeric
values; compatibility of floating-point display and rounding outside the
locked probes remains open rather than approximating canonical data.
