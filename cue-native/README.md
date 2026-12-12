# CUE-native Weaver registry

[Shared CUE registry model](MODEL.md): the resolved contract behind
publication, docs, checks, stats, and comparisons.

For an offline Linux installation, see [installing the paired Weaver and CUE
runtime](LINUX-RUNTIME-INSTALL.md). The [staged dependency CLI](STAGED-DEPENDENCY-PAYLOAD.md#local-cli-readback)
verifies named metric and span payloads from explicit local artifacts. The
[historical wire witness](PUBLISHED-DEPENDENCY-WITNESS.md) is a separate
readback, not a declaration or selection. For V2 source checks that must
run before defaults, see the [explicit authoring policy](BEFORE-RESOLUTION-POLICY.md).

Author a metric and reusable attribute definitions directly in CUE, check them,
and emit instrumentation-oriented JSON with the CUE CLI:

```sh
cue vet -c cue-native/registry.cue cue-native/testdata/http/*.cue
cue export cue-native/registry.cue cue-native/testdata/http/*.cue -e output
./cue-native/test.sh
```

Use the official CUE OSS v0.18.0 executable. Standalone contracts declare
their language version per file during the migration. A v0.17.0 declaration
retains the earlier source rules, not the old evaluator. A v0.18.0
declaration opts that contract into the newer language. The common
registry still uses the v0.17.0 rule for closed structs.
Do not put these standalone contract files inside a CUE module that already
declares its language version. No Rust build, YAML registry input, Rego,
MiniJinja, or jq is needed to author, validate, and export this slice. The test reads
upstream's checked-in YAML golden solely as an independent compatibility oracle;
the emitted JSON is a named metric projection, not a full `resolved/2.0` package.

The two authoring files unify under a single registry contract. An attribute
reference resolves by key. Notes and examples may be refined at the use site,
with explicit precedence limited to those fields; the base definition is not
changed. A missing reference, a conflicting definition, a wrong example type, an
unknown metric field, or an empty signal catalog fails the check. The test compares
both resolved attributes and the histogram contract with upstream's v2 HTTP
fixture under `crates/weaver_resolver/data/registry-test-v2-1-everything`.

## Package a local v2 registry

The same CUE input can produce a Weaver publication manifest and resolved
registry. Pass a fresh destination whose parent directory already exists. The
filesystem adapter uses GNU coreutils and stages both files before publishing
the directory. It will not overwrite an existing package.

```sh
./cue-native/package.sh ./http-package cue-native/testdata/http/*.cue \
    cue-native/testdata/package/publication.cue
./cue-native/test-package.sh
```

The output contains `manifest.yaml` and `resolved.yaml`; YAML is the existing
wire format, not the authoring format. CUE generates the catalog indices,
use-site refinements, and publication metadata. The test requires Weaver
0.29.0 to compare both parsed artifacts and to package a downstream registry
that references an attribute from the CUE package. Weaver runs only as an
oracle and consumer in the test, never in the CUE packaging path.

CUE authoring, v2 import, packaging, and text stats support all four metric
instruments: counter, up-down counter, gauge, and histogram. The package
path supports local registries and the pinned-provider workflow below.
String, signed 64-bit integer, boolean, and finite double attributes support
scalar and array examples, including typed use-site overrides. Packages
support local refinements and a versioned publication URL. Missing metric
requirement levels mean recommended in the materialized view but remain
absent in publication artifacts, as in stock Weaver. Enum attributes are supported as described below; template and `any` are not yet supported.

The fork's CLI exposes the same scope through an explicit CUE entry point,
without requiring the shell adapter or a source checkout at runtime:

```sh
weaver registry package --v2 --skip-policies=true \
    --cue-file cue-native/testdata/http/attributes.cue \
    --cue-file cue-native/testdata/http/metric.cue \
    --cue-file cue-native/testdata/package/publication.cue \
    --resolved-registry-uri resolved.yaml -o ./http-package
```

Use a new output directory. Put the official CUE OSS v0.18.0 executable on
PATH. The CLI uses bundled contracts; pass standalone files in package
`registry`. In
project config, `[package].cue_file` is a list of paths. CUE validates the input
and serializes both artifacts before the host creates the output.
With policies enabled, pass the scoped CUE policy described below. If no CUE
policy is supplied, the CUE route refuses rather than omitting enabled checks.
An effective `--skip-policies=false` overrides even a project configuration
that skips policies. The YAML route keeps its existing policy behavior. There
is no fallback after CUE validation or policy errors.

Build the UI as described in [CONTRIBUTING.md](../CONTRIBUTING.md), then
build the fork with `cargo build --locked --bin weaver` and run
`./cue-native/test-package-cli.sh` with stock Weaver 0.29.0 provided via
`WEAVER` and CUE on PATH.

## Import a supported Weaver v2 definition

Existing single-document `definition/2` YAML files in the supported metric and
attribute subset can be read as migration inputs. CUE validates the document
and checks declaration and reference identities before projecting lists into
maps. This rejects duplicate occurrences even if both entries are identical;
native named CUE constraints can still be unified intentionally.

For interoperable YAML, use unpadded decimal for integers and quote
digit strings. The native CLI rejects ambiguous leading-zero integer
spellings before CUE decoding in local directory, authored-enum, and
staged dependency intake. Standalone shell imports use CUE's YAML
lexical rules instead. For instance, CUE 0.18.0 can read plain `-0123`
as octal `-83` where another reader reports decimal `-123`; choose an
unpadded number or quote the text before passing it to a shell adapter.

```sh
./cue-native/import-v2.sh crates/weaver_resolver/data/registry-test-v2-1-everything/registry/http.yaml
./cue-native/test-import-v2.sh
```

The importer emits the same metric descriptor as native CUE authoring. It
rejects unsupported shapes instead of silently accepting them. It does not
implement manifests, multi-file dependencies, inheritance, or mixed v1/v2
resolution. The test compares rejection behavior to Weaver 0.29.0.

## Check a post-resolution policy in CUE

The first policy reports each metric that uses a forbidden attribute key.
Declaring that key without referencing it is allowed. The command prints a JSON
report and exits nonzero on a policy finding. The test compares both cases and
the normalized finding against Weaver 0.29.0 running its existing Rego rule.

```sh
./cue-native/check-policy.sh cue-native/testdata/http/*.cue cue-native/testdata/policy/definition.cue
./cue-native/test-policy.sh
```

## Import a bounded mixed V1/V2 registry

`./cue-native/import-mixed.sh legacy.yaml definition.yaml > registry.cue`
normalizes supported local attributes, metrics, base spans, named events,
and explicit-role V1 base entities to the same
CUE model. Pass that file with a publication CUE file to the normal native
check/package CLI. At least one V1 file is required. Unsupported fields
and duplicate identities fail closed. A single local extension of an explicitly
public V1 attribute group is supported. V1 enums retain exact typed member
values, ordering, metadata and whether a value was authored or defaulted.
For local inspection, `--with-sources` retains decoded declarations and source
paths alongside the normalized registry; it is required for legacy
attribute-group display names that are not part of the normalized model.
This is not a byte-preserving YAML rewrite.

## Emit sample telemetry from a CUE registry

```sh
weaver registry emit --v2 --cue-file registry.cue --cue-file publication.cue \
    --skip-policies --stdout
```

Use `--cue-policy-file policy.cue` instead of `--skip-policies` to evaluate
an explicit CUE policy before emitting. Validation and policy failures
produce no telemetry. The Rust SDK still owns the output and transport;
stdout fixtures compare event, histogram, and span samples to stock Weaver.
A loopback gRPC test verifies received log content and zero samples for
invalid input. TLS, other transport variants, and live fleet paths are not
qualified.

## Replay telemetry against a CUE registry

```sh
weaver registry live-check --v2 --skip-policies --cue-skip-live-advice \
    --cue-file registry.cue --cue-file publication.cue \
    --input-source samples.json --input-format json --format json
```

This path supports local JSON replay against dependency-free base spans
with scalar attributes. It uses the Rust replay and built-in checks with
the CUE registry; matching, scoped findings, and thresholds match the stock
fixture. It does not load legacy registry policy, live advice, or output
templates. Unsupported inputs, custom outputs, and network modes are
refused, not silently redirected to the legacy resolver.

Replace `--cue-skip-live-advice` with `--cue-illegal-namespace-advice`
to evaluate the single built-in namespace collision rule in CUE. This
does not enable other built-in or custom advice. Use
`--cue-invalid-attribute-format-advice` to enable the scalar formatting rule,
alone or alongside namespace advice. Use `--cue-namespace-shape-advice` for
the missing namespace and existing namespace extension rules. CUE computes
the candidate findings once per observed key from the same validated snapshot,
then the replay uses each occurrence's actual registry match to select the
bound or unbound extension findings. Rust retains replay, finding filters,
and exit thresholds.

## Draft a registry from telemetry in CUE

`weaver registry infer --format cue` writes a typed
`registry.inferred.cue` proposal instead of the default YAML.
It preserves inferred absences and empty descriptions rather than making
them up, and refuses to overwrite an existing proposal. A proposal is
not a publishable registry definition.

## Browse a CUE registry over MCP

`weaver registry mcp --cue-file registry.cue --cue-file publication.cue`
serves a dependency-free CUE snapshot over stdio. Browse and search reply
from the validated package projection. In this mode, live checking and
registry replacement are not advertised or callable.

On Linux, explicitly add `--cue-advice-policy-file advice.cue` (and optionally
a JSON denylist with `--cue-advice-data-file`) for the separate
`cue_live_check` tool. Only bounded standalone string-attribute batches
are accepted. CUE builds the plan once at startup; restart the process to
load edited inputs. See [the exact advice contract](MCP-EXACT-ADVICE-ADAPTER-DESIGN.md).

## Export a materialized registry for compatibility

The deprecated `weaver registry resolve --v2 --cue-file registry.cue
--cue-file publication.cue --skip-policies` command exports the bound v2
view of a dependency-free snapshot. It supports built-in YAML, JSON,
JSONL and mute, not custom filters or lineage. With `--cue-policy-file`
instead of `--skip-policies`, validation and policy failures leave any
existing output untouched. Prefer `registry package` for distribution.

## Browse a CUE registry locally over HTTP

`weaver serve --cue-file registry.cue --cue-file publication.cue --skip-policies`
serves a validated dependency-free snapshot on loopback. Use
`--cue-policy-file policy.cue` instead of skipping policy to check it first.
The read-only API supports schema, statistics, lookup, and search. It uses
same-origin access and does not evaluate jq queries.

## Enforce a CUE policy at packaging time

A CUE package policy can forbid a named attribute from being **required**
on a metric. An exact exception for one metric does not suppress the same
rule on other metrics. The policy reads a materialized view containing
each attribute's key and requirement at its use site, not the publication's
catalog indexes. Findings use Weaver's normal policy diagnostic format.

```sh
weaver registry package --v2 \
    --cue-file cue-native/testdata/package-policy/registry.cue \
    --cue-file cue-native/testdata/package/publication.cue \
    --cue-policy-file cue-native/testdata/package-policy/policy.cue \
    --resolved-registry-uri resolved.yaml -o ./policy-checked-package
```

This path supports the explicit CUE policy only. It refuses Rego policy paths,
Weaver finding filters, policy coverage/timeout overrides, and policy skipping
when a CUE policy is selected. CUE exclusions use exact rule ID, signal type,
and exact signal name (or `signal_names` stock globs). The CLI compiles
patterns and the CUE policy applies the resulting matches. For a metric attribute finding,
an optional exact `context: {attr: "http.route"}` limits an exclusion to
that attribute without suppressing other findings on the same metric. The compatibility route still
handles Rego. Run `./cue-native/test-package-policy.sh` to compare the
findings, scoped exclusion, and accepted artifacts with stock Weaver 0.29.0.

### Check without publishing

Use the same optional policy and source files with `registry check` when you
want validation without writing either artifact:

```sh
weaver registry check --v2 \
    --cue-file cue-native/testdata/package-policy/registry.cue \
    --cue-policy-file cue-native/testdata/package-policy/policy.cue
```

CUE check and package share policy validation. CUE inputs reject the legacy
baseline flag. Use `--cue-baseline-file` with independently validated CUE
source for span removals or `packagePolicy: metric_shape_changes: true` to
check a previously stable metric's unit and instrument.
`packagePolicy: metric_binding_additions: true` checks new non-opt-in
bindings on a same-name, previously stable metric. This includes
opt-in promotion and inherited or conditional additions; it is not a
metric binding removal check.

`packagePolicy: attribute_type_changes: true` reports type changes on
same-key local attributes that were stable in the baseline. It compares
scalar, array, any, and template tags, and transitions into or out of a
nonempty enum. An empty enum keeps its stock diagnostic type
`{members: []}`. Changes within a nonempty enum, removed attributes, and
stability changes are separate compatibility rules, not covered by this
switch. Run `test-attribute-type-baseline.sh` for stock finding parity.

`packagePolicy: event_binding_removals: true` reports dropped effective
binding keys on a same-name event that was stable in the independently
validated baseline. It protects all baseline binding keys, including
opt-in, conditional, and development attributes. A change to a retained
binding's requirement or the disappearance of the whole event is outside
this rule. Run `test-event-binding-baseline.sh` for stock finding parity.

## Generate and update stock-compatible span documentation

Use the `cue-otel-span-markdown` target with `registry generate` to write a
fresh span page tree or with `registry update-markdown --target` to refresh
exact stock span selectors of the form
`<!-- weaver .registry.spans[] | select(.type == "myapp.request") -->`.
Both use the same CUE span body. Optional `otelSpanMarkdown` title and
acronym settings can humanize headings with matching links. Unsupported annotations and directives
are refused before output. This is not a general jq or template replacement.

## Generate active event pages and update exact event snippets

The `cue-otel-event-markdown` target writes scoped namespace `events.md`
pages or updates the exact stock marker
`<!-- weaver .registry.events[] | select(.name == "myapp.job.completed") -->`.
Default generation omits deprecated events without deleting them from the
model. Exact selectors can also update the qualified obsoleted-event
shape (single-line deprecation note and supported string attribute
bindings). Other deprecated event shapes are refused before editing files.

## Generate entity namespace pages

Use `registry generate --v2 --skip-policies --cue-file registry.cue
cue-otel-entity-markdown output` to create a fresh tree of
`<namespace>/entities.md` pages. The bounded target renders active entities
and supported renamed and obsoleted entities in their namespace. A namespace
with no current entities retains the empty current table and the deprecated
section from stock. Unsupported enum examples or legacy template options are
rejected before writing. Exact entity snippet updates are not part of this
target. Use `qualify-otel-entity-pages.sh --native` with the pinned packages
checkout for stock parity and the documented import normalization boundary.

## Generate metric documentation without templates

The `cue-metric-markdown` target generates the same metric namespace pages
as the stock v2 Markdown fixture, without running jq or MiniJinja. It writes
`metrics/<namespace>.md` under a fresh output directory. The target is scoped
to lowercase dotted metric names with a simple namespace; it does not generate
the registry index or attribute pages.

```sh
weaver registry generate cue-metric-markdown ./metric-docs --v2 --skip-policies=true \
    --cue-file cue-native/testdata/instruments/registry.cue
```

This target accepts the same explicit CUE policy as packaging via
`--cue-policy-file`. Without a CUE policy, it requires effective policy
skipping; it never silently ignores enabled policy checks. Run
`./cue-native/test-metric-markdown.sh` to compare generated bytes and test
policy refusal, invalid names, and unchanged output on repeat.

## Generate a registry Markdown tree

```sh
weaver registry generate cue-registry-markdown ./registry-docs --v2 --skip-policies=true \
    --cue-file cue-native/testdata/entities/registry.cue
```

This target generates the stock v2 fixture's `registry.md`, canonical attribute
namespace pages, and metric namespace pages for the supported CUE model. The
index includes events, entities, and spans. Attribute pages use declared
attributes, not use-site overrides. Attribute groups, external templates, and
code-generation annotations are outside this slice. Namespace roots must be
lowercase ASCII alphanumerics starting with a letter. The target requires a
fresh destination and the same explicit policy decision as metric generation.
`./cue-native/test-registry-markdown.sh` checks complete, nonempty output trees
against Weaver 0.29.0 and checks refusal of unsafe keys before writing.

### Link span attributes in generated and handwritten Markdown

Add a CUE input with `markdownLinks` to enable span attribute reference blocks:

```cue
package registry

markdownLinks: {
    registryRoot: "/docs/registry"
    upstream: "https://example.com/schemas/provider/1.0.0": "https://example.com/attributes/{namespace}.md"
}
```

Pass the same CUE inputs to `registry generate cue-registry-markdown` and to
`registry update-markdown --target cue-registry-markdown`. For the latter, use
`<!-- semconv registry.spans.SPAN_TYPE -->` followed by a closing
`<!-- endsemconv -->`. The generated index and the exact snippet use the same
reference block. Local links point to anchored rows under
`{registryRoot}/attributes/`. Imported attributes use the exact schema URL
from resolved provenance; without a map entry the key remains plain text.
The URL is rendered, not fetched. This covers span references, not a general
port of the external Markdown package or its jq directives.

`./cue-native/test-markdown-links.sh` verifies the shared output and link
fallback. `qualify-markdown-oracle.sh` tests the pinned external corpus against
stock Weaver 0.29.0; set `WEAVER_CLI` as well to check the native link
projection against its cross-registry fixture.

## Author, import, check, and package local spans

The CUE route accepts local spans with all five standard kinds, a span-name
note, explicit attribute references, and optional sampling relevance on each
reference. It preserves the difference between omitted, false, and true
sampling relevance in the package and defaults an omitted signal requirement
to recommended only in the materialized view. A registry may contain spans
without metrics. The bounded metric policy and metric Markdown target still
cover only metrics.

```sh
./cue-native/import-v2.sh --signals cue-native/testdata/spans/model.yaml
weaver registry check --v2 --skip-policies=true \
    --cue-file cue-native/testdata/spans/registry.cue
weaver registry package --v2 --skip-policies=true \
    --cue-file cue-native/testdata/spans/registry.cue \
    --cue-file cue-native/testdata/package/publication.cue \
    --resolved-registry-uri resolved.yaml -o ./span-package
```

The original import command without `--signals` still emits the metric
projection. Span templates, span links, attribute groups, and refinements
beyond local span policy annotations are outside this span slice. Stock Weaver
can consume the default and annotation-only span refinements. Run
`./cue-native/test-spans.sh` to verify authored vs. imported data, decoded
package parity, stats, dependency consumption, and invalid-input refusal.

### Check span removals against a separate CUE baseline

Put `packagePolicy: span_removals: true` in a standalone CUE policy file:

```sh
weaver registry check --v2 --cue-file head.cue \
    --cue-baseline-file baseline.cue --cue-policy-file span-compatibility.cue
```

This rule reports a missing span unless the head has a local
`registry.span_refinements` entry for that exact removed name, with an optional
`span.` prefix, and an effective `annotations.compatibility.policy_exceptions`
list containing `"span_missing"`. The refinement's `ref` must point to a
declared head span. A baseline annotation, a different namespace, or an
unrelated refinement cannot waive it. Head and baseline are validated
separately. The rule does not compare attributes, stability, or kind changes,
and does not change `registry diff`.

Run `test-span-baseline.sh` for the local policy and published-refinement
checks, and `qualify-span-baseline-oracle.sh` with the pinned OpenTelemetry
Weaver Packages checkout for exact external finding parity.

### Author array-valued attributes

The shared model supports `boolean[]`, `double[]`, `int[]`, and `string[]`.
For an `int[]` attribute, `examples: [1, 2]` is one array sample;
`examples: [[1, 2], [3]]` is a list of array samples. Both preserve order and
duplicates. A scalar, a mixed scalar/nested list, and an element of the wrong
type fail validation, including when supplied at a use site. Array examples
are preserved when importing definition YAML, exporting the resolved model,
or publishing the supported v2 package.

### Author enum attributes

Enum members are ordered. An omitted member value resolves to its ID as a
string, without changing explicitly supplied values such as `false` or `0`.
The resolved model records authored presence in `explicit_enum_values`;
the stock publication format carries only effective values and therefore
cannot reconstruct original omission. Canonical package readback preserves
order, effective values and deprecation. The native model requires unique member IDs even though stock bare packaging
accepts duplicates. Separate OpenTelemetry naming policies can impose value
or generated-name uniqueness.
Enum examples are scalar values or lists of scalars, not a closed choice
among declared members.

### Generate a v2 diff from two CUE registries

Provide a versioned `publication.schema_url` in each snapshot:

```sh
weaver registry diff --v2 --format json \
    --cue-file head.cue --cue-baseline-file baseline.cue
```

This compares the resolved local attribute and signal model. The JSON
uses the stock CLI categories (including `resources` for entities) and version
envelope. A newly deprecated retained signal can be renamed while its
replacement is added. Deleting the signal instead reports removal; it does not
infer a rename. Same-name changes to fields such as units do not emit generic
updates, matching stock Weaver 0.29.0. Use `registry check` for compatibility
policy. Select `--format markdown` for the built-in report, rendered from the
same CUE changes. Built-in `ansi` (default) and `ansi-stats` use that
change set too, omitting group rows as stock does. CUE gives renamed entries a
deterministic identifier order even where stock output order can vary.
With `-o DIRECTORY`, the native path writes `diff.json`, `diff.md`, or
`diff.txt` without overwriting an existing report. Dependency-backed input
and custom templates are outside this slice.

The ordinary V2 `registry diff --format markdown` command also has a
built-in renderer in a build without Jinja. It takes the existing legacy
resolved diff as input; it does not activate CUE for default builds or
replace custom templates. With ordinary `--output`, successful rendering
can replace the existing report, as before. Rendering failure leaves it
unchanged. For this engine-free stock report only, a missing rename
note is shown with stock's fallback text, and an explicitly empty note
is displayed as empty. The canonical note and structured diff stay
unchanged. The Jinja compatibility report retains its prior display behavior.

### Generate a local span entity identity report

`weaver registry generate cue-local-entity-identity REPORT-DIR --v2
--skip-policies --cue-file registry.cue --cue-file publication.cue` renders
`entity_identity.txt` for exactly one base span in a dependency-free CUE
snapshot. The report follows the selected span's ordered local entity
associations, including the identity of local entity refinements. Bring
explicit CUE files; this target does not take a YAML registry path, custom
templates or project config. It refuses an existing destination. It does not
change the stock Forge `entity_lookup` target or ordinary generation defaults.

## Import base events from one pinned provider

`read-event-catalog.sh PACKAGE_DIR` reads a dependency-free published
provider. For a consumer with `registry.event_selectors`, pin that
provider with `provider_schema_url` and list glob `patterns`. This selects
visible base events, not published refinement IDs. Unmatched patterns
produce one warning per occurrence. Overlapping matches do not duplicate
events, and attribute ownership and authored requirement presence stay
distinct. This bounded path refuses other dependency modes. It allows at most one
local child of a selected base event, with a note or eligible binding
removals. The child retains external attribute owners but does not inherit
the base event's signal provenance.

## Author, import, check, and package local events

Use `registry.events` keyed by event name, with local attribute references.
Use the same `--signals`, `check`, and `package` entry points described for spans.
Event-only registries work without a placeholder metric or span. The package
preserves notes, use-site attribute refinements, and omitted versus explicit
signal requirements. Imported events and event refinement fields beyond brief and local associations
remain on the legacy input path. Stock Weaver can refine an event
loaded from the package. Run `./cue-native/test-events.sh` to verify the workflow.

## Local entities and association inheritance

An entity specifies its identity by local attribute key and may have
description attributes with separate requirements. Metrics, spans, and
events can associate with declared local entities using bare names and
nested `one_of` / `all_of` expressions. Unknown leaves are rejected. This
path does not resolve entity refinements or owners from dependencies.

`registry.event_refinements` accepts a local base event and optional brief
and association overrides. Omit `entity_associations` to inherit, set
`[]` to clear, or supply a nonempty list to replace. An empty resolved
association list is omitted in the package, matching stock Weaver.
`./cue-native/test-entities.sh` compares both native CUE and YAML import
packages against stock, decodes the entity identity/catalog references,
checks all three refinement cases, and verifies stats.

## Report registry stats directly from CUE

```sh
weaver registry stats --v2 --cue-file cue-native/testdata/instruments/registry.cue --format json
```

The CLI supports text, JSON, YAML, JSONL, and mute for the supported CUE metric, span, event, and entity
registry. It matches Weaver's text report byte for byte in the fixtures and
matches the structured fields, with metric and event names and entity types sorted rather than left in
stock Weaver's unspecified order. `-o DIR` writes the standard `stats.*` file
without replacing an existing one. Mute still validates the registry. Custom
stats templates stay on the legacy path.

`./cue-native/test-stats-cli.sh` checks all five formats against stock Weaver.
`./cue-native/test-stats.sh` also verifies standalone text reporting with CUE.

## Reference an attribute from a pinned local package

Set `registry.attribute_dependency` to the exact provider schema URL and
refer to the attribute by key in the local signal. Read the provider's two
local package artifacts into a CUE input, then pass it alongside the local
registry and publication files:

```sh
./cue-native/read-provider.sh ./provider-package demo.scope > ./provider.cue
weaver registry package --v2 --skip-policies=true \
    --cue-file cue-native/testdata/dependencies/registry.cue \
    --cue-file ./provider.cue --cue-file ./publication.cue \
    --resolved-registry-uri resolved.yaml -o ./dependent-package
```

The provider reader accepts `manifest.yaml` and sibling `resolved.yaml`
from one dependency-free v2 package. It reads only canonical exported
attribute definitions, not use-site rows. It rejects unsupported attribute
metadata, including excluded definitions, rather than discarding it. Package
and pin URLs must agree; collisions with local declarations and self
dependencies are rejected. The materialized view uses the provider schema URL,
and the package encodes that URL as its own dependency index. The provider
attribute is not re-exported by the dependent registry.

This direct-attribute path does not fetch packages, follow transitive
dependencies, upgrade pins, or resolve dependency-scoped entity identities. `./cue-native/test-dependencies.sh` verifies the direct path
against stock Weaver. A downstream stock registry loads the CUE package with a
local schema URL override for the provider and verifies the distinct owners of
the imported signal and the attribute it uses.

## Import a metric through a pinned local chain

A separate, bounded workflow imports one metric from a middle package that
declares one dependency-free leaf package. Set `registry.metric_import` to
the metric name and the exact middle and leaf schema URLs. Then prepare the
companion input and use the same CUE CLI entry points:

```sh
./cue-native/read-metric-provider.sh ./middle-package ./leaf-package root.hits > ./import.cue
weaver registry package --v2 --skip-policies=true \
    --cue-file cue-native/testdata/transitive/registry.cue \
    --cue-file ./import.cue --cue-file ./publication.cue \
    --resolved-registry-uri resolved.yaml -o ./imported-package
```

The middle metric keeps its own origin and its attributes keep theirs.
The manifest declares only the direct middle dependency; the resolved
package indexes both middle and leaf. The `dependencyGraph` CUE projection
keeps the two declared edges rather than adding a root-to-leaf edge. An
imported metric does not grant local signals access to the leaf's attributes.
`./cue-native/test-transitive.sh` compares both artifacts and stats with stock
Weaver, verifies a same-key local declaration does not capture the imported
reference, and re-imports the resulting package with stock Weaver.

This scope requires exact pins, scalar attributes and a single local chain.
It does not resolve remote packages, entity associations on imported
metrics, or compatible-version upgrades.

## Import one exact metric through two branches

For a diamond with two direct providers that re-export the same leaf metric,
add `peer_schema_url` to the same `registry.metric_import` pin. Generate two
companion files with the same exact metric name and leaf package:

```sh
./cue-native/read-metric-provider.sh ./left-package ./leaf-package demo.hits > ./left.cue
./cue-native/read-metric-provider.sh --peer ./right-package ./leaf-package demo.hits > ./right.cue
weaver registry package --v2 --skip-policies=true \
    --cue-file cue-native/testdata/diamond/registry.cue \
    --cue-file ./left.cue --cue-file ./right.cue --cue-file ./publication.cue \
    --resolved-registry-uri resolved.yaml -o ./diamond-package
```

Both branch exports must match the exact pin and have one original owner
and the same payload. Re-exporting one metric through two branches emits it
once. A same-named metric with a different original owner fails before
publication. The manifest still lists both direct branches, and the resolved
package has one leaf provenance index. `./cue-native/test-diamond.sh` checks
the success and rival-owner cases against stock Weaver and proves companion
order does not change output.

This covers one exact name on both branches, not general graph traversal or
glob selection. When adding glob or multi-selector imports, match each
selector independently before deduplication. Use the pinned native
[`test_parity_unmatched_imports`](../crates/weaver_resolver/tests/v2_parity.rs)
as a warning oracle: an unmatched selector is distinct from a rival definition,
and overlapping selectors for one output must not generate false warnings.

## Remaining migration boundaries

| Upstream capability | What must pass before retirement |
| --- | --- |
| Registry check, resolve and package | Broaden the native contract to all supported v2 signals and attribute types, dependency graphs, refinements, provenance and diagnostics; explicitly handle or retire legacy v1/mixed input. Preserve default policy enforcement before routing other inputs to CUE. |
| Comparison and diff | Match added, removed and changed definitions, deprecation and compatibility policies, and structured diff output. |
| Generate, update-markdown, diagnostics and stats | Broaden Markdown and extend stats to attribute groups; port custom outputs and retire MiniJinja/jq only when all retained consumers no longer need them. |
| Live-check | Port rules and finding/report data; retain the OTLP receiver, decoding, stream lifecycle and bounded aggregation in the host. |
| Emit, infer, search, MCP and serve | Keep existing transport and effects; qualify any CUE-backed registry/config changes at each public entry point before removing the old path. |

For dependency resolution, use upstream's
[`top_rebind` registry](../crates/weaver_resolver/data/entity-assoc-imports/top_rebind)
as a parity case. Resolve the two `host` entities separately: the top entity's
identity is `top.host.uid`, but the imported middle metric remains associated
with base's `host.id`. Compare schema URLs and attribute keys after decoding
indices in each package, then check the materialized view. Matching names or
copying source indices into the output package is not sufficient. Treat
compatible-version upgrades as a separate acceptance check. The native
[`test_parity_diamond_checked_upgrade` and
`test_parity_upgrade_newly_excluded_items_fail`](../crates/weaver_resolver/tests/v2_parity.rs)
fixtures cover a child bound to C 1.1.0 when the root chooses C 1.2.0.
A selected visible attribute supplies the new brief and stability without
changing the child's required use-site level. If C 1.2.0 still has the key
but excludes it, packaging must fail with the original and selected URLs
rather than reuse the definition from 1.1.0.

No global dependency has been removed by these slices. The narrow validation,
resolution, packaging and policy paths do not require Rego, MiniJinja, jq or a
Rust build; the upstream product still uses its existing engines elsewhere.

### Select metrics across pinned local branches

Use `registry.metric_selectors` instead of the single `registry.metric_import`:

```cue
registry: metric_selectors: {
    providers: ["https://left.example/schemas/1.0.0", "https://right.example/schemas/1.0.0"]
    patterns: ["demo.{frontend,backend}.count", "demo.backend.count"]
}
```

Generate one companion per direct branch with
`cue-native/read-metric-provider.sh --catalog BRANCH_PACKAGE LEAF_PACKAGE`.
Pass both companions and the registry as `--cue-file` inputs to the Weaver
CLI. Each branch must have one pinned, dependency-free leaf. The reader
validates the catalogs before emitting facts: unsupported metric shapes and
stale re-exports fail rather than silently disappearing. This slice does not
resolve packages from the network, select compatible versions, or import
other signal kinds.

The CLI uses the same globset matcher as Weaver. It passes one match row per
selector into CUE, which groups by canonical metric name and checks original
ownership and resolved payload agreement. Overlapping selectors and multiple
paths to the same metric do not duplicate it. Unmatched selectors use
Weaver's warning diagnostic and do not stop publication; malformed patterns
stop before any artifacts are written. Same-name local collisions are still
refused on this bounded path. Use the CLI for selector input: direct
`cue export` does not provide the host matcher.

### Rebind metric attributes to a newer compatible provider

For a single metric branch and two staged attribute-only provider versions,
set `registry.metric_attribute_upgrade` to the newer provider's schema URL.
Give the CLI the branch's original catalog and a companion produced with:

```sh
cue-native/read-metric-provider.sh --catalog BRANCH_PACKAGE ORIGINAL_PACKAGE > branch.cue
cue-native/read-attribute-upgrade.sh ORIGINAL_PACKAGE SELECTED_PACKAGE > upgrade.cue
weaver registry package --v2 --skip-policies --cue-file root.cue \
  --cue-file branch.cue --cue-file upgrade.cue --resolved-registry-uri resolved.yaml \
  -o published
```

The two providers must be stable numeric releases of the same registry and
major version, and the selected version must be newer. The root publishes
the branch and newer provider, not the superseded dependency. A metric
remains owned by its branch; only uses bound to the original provider move.
The new provider supplies type and stability. Brief, note, and examples
update independently when they equal the original provider's values. A
distinct use-site value and the requirement level remain intact.

An absent or excluded attribute in the newer provider is an error. The
original package is required: this path matches stock Weaver when it has the
original definition, not stock's fallback when that baseline is unavailable.
This slice does not discover versions, upgrade metric owners, or upgrade
entity associations, deprecations, or arbitrary annotations.

### Preserve entity bindings on imported metrics

The existing pinned metric reader also handles associations that are already
bound to entities owned by either of the two supplied packages. It preserves
the owner on every leaf of a nested `all_of` or `one_of` expression. The registry
output carries schema URLs; publication encodes those URLs against its own
dependency order. A same-named entity in the root cannot capture the binding.

For local inspection, `metricAssociationTargets[ownerURL][entityType]` gives
the verified canonical identity attributes. It does not publish or import
those entities and cannot authorize newly authored local associations. This
path normally requires both original packages and local scalar identity
declarations. For an already-bound metric association, the offline
`read-metric-provider.sh --reexport MIDDLE_PACKAGE METRIC_NAME` mode accepts a
middle re-export only when its manifest plus resolved package attest the edge
to the original owner and the entity and its identity row carry matching
provenance. The unobserved leaf is in the dependency closure, but its own
adjacency is left unknown. In offline mode the metric and any metric
attributes must be middle-owned. Combining this with a provider-version
upgrade is refused until entity upgrade semantics are implemented.

See [migration acceptance inventory](MIGRATION.md) for remaining workflows
and the checks required before removing legacy engines.

### Update exact metric snippets in place

The `cue-metric-markdown` target also updates existing v2 metric markers:

```markdown
<!-- semconv registry.metrics.app.completed -->
- `app.completed` - Completed requests.
<!-- endsemconv -->
```

Unlike stock Weaver 0.29.0, this target diagnoses a missing closer and
leaves the entire input untouched, including handwritten prose after the
opening marker.

Set `[update-markdown].markdown_dir` in the project TOML, then run
`weaver registry update-markdown --v2 --target cue-metric-markdown --cue-file registry.cue`.
Add `--dry-run` to detect stale snippets without writing. This uses the same
CUE rows as namespace generation and doesn't open a Jinja target or execute
jq. It preserves bytes outside the marked regions and does not rewrite
unchanged files. The entire input tree is validated before any replacements;
each changed file is replaced atomically, not as a directory-wide transaction.
Other marker types, inherited legacy template settings, and marker arguments
are refused on this target.


### Grouped local attributes for generators

`weaver registry generate --v2 --skip-policies --cue-file registry.cue cue-grouped-attributes out`
writes `out/grouped-attributes.json` from the validated canonical local definitions.
The CUE projection groups attributes by the first segment of the key and sorts
namespaces and keys. It honors `annotations.code_generation.exclude: true`
by default. To include those definitions in this output, pass a second
`--cue-file` containing:

```cue
package registry
groupedAttributeOptions: ignore_code_generation_annotations: true
```

The setting is local to this projection. Code-generation exclusion does not
change publication or dependency visibility, and dependency exclusion does not
hide an attribute from its owner's generation. This JSON is not the stock
Forge context as a whole: it projects local definitions only and does not
invent source-file provenance. It does not run arbitrary Jinja or jq.

### Fixed Rust attribute module index

An explicit native target can generate just the original Weaver V1 codegen
attribute module index from a CUE-converted registry with its authored witness:

```sh
cue-native/import-mixed.sh --with-sources client.yaml error.yaml server.yaml > registry.cue
weaver registry generate --v2 --skip-policies --cue-file registry.cue \
  cue-local-rust-attribute-index out
```

The fixed target uses V2's canonical model to render the bounded V1 template
semantics, not the V2 stock Rust Forge target. It accepts dependency-free local
V1 direct definitions in `registry.*` groups with retained origin and codegen
selection facts, at most 64 attributes and 16 selected lowercase namespaces.
The V1 dotless fallback is `other`; deprecated or codegen-excluded definitions
do not contribute namespaces. No project configuration, templates, custom
parameters, or policy overrides are used. Only `attributes/mod.rs` is written;
the namespace implementation files and legacy Rust target remain separate.
Linux requires an existing caller-owned, non-group-writable output parent.
The complete file tree is published using no-replace atomic rename.

### Fixed Rust attribute namespace child

The separate explicit namespace target emits exactly one tested child module:

```sh
cue-native/import-mixed.sh --with-sources client.yaml > client.cue
weaver registry generate --v2 --skip-policies --cue-file client.cue \
  -D namespace=client cue-local-rust-attribute-namespace out
```

Select exactly one of `client` or `server`. The typed CUE slice accepts the
two original stable scalar definitions for the selected namespace, with
closed local authored shapes and exact canonical/source-fact agreement.
The independently checked host capability is one literal
`attributes/client.rs` or `attributes/server.rs` artifact, published in
a fresh Linux output tree without replacing existing output. Use the
separate explicit index target for `attributes/mod.rs`. This does not
substitute either partial tree for Forge's full Rust target, and rejects
project/template overrides, nonselected namespaces, and unsupported
comment/attribute shapes.

The separate enum projection also admits `-D namespace=error` on the same
explicit child target. It is limited to the local stable `error.type` string
enum with one explicit `other` member and the qualified plain-text,
simple bullet and inline `error.type` documentation shape. The retained
original definition and selected canonical attribute must agree. It emits only
`attributes/error.rs` with a fresh Linux atomic no-replace output tree. General
enum sets, Markdown/Jinja behavior and jq-configured Forge generation are
not replaced; explicit native generation still rejects those overrides.

For offline, explicit metric schema rename plans with no receiver or deployment
effects, see [OTLP schema plan](OTLP-SCHEMA-PLAN.md).
