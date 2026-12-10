# Weaver's shared CUE registry model

`#ResolvedRegistry` is the semantic contract. `resolvedRegistry` is its
concrete value for one validated snapshot. Authoring data, stock wire formats,
template contexts, policy reports, and observed telemetry are not alternate
sources of registry truth.

```text
CUE declarations   definition/2 importer   pinned dependency facts
        └───────────────────┬───────────────────┘
                            v
              validate, bind, refine in CUE
                            v
        #ResolvedRegistry  (weaver.cue/resolved/1)
                            |
      +--------------+---------------+-------------------+
      |              |               |                   |
 package + stats  docs + policy  diff / baseline   future adapters
                                                  (live + services)
```

## What the contract represents

| Area | Contract |
| --- | --- |
| Snapshot | Optional versioned publication metadata. A local editing or live validation workflow need not pretend it has published a schema. Publication and diff require their metadata at the boundary where needed. |
| Definitions and uses | `attributes.local` contains declarations in this registry. `attributes.visible` adds specifically imported definitions with their owner URLs. Signal uses contain effective constraints and metadata, including use-site overrides; these do not mutate canonical definitions. |
| Signals | Metrics, spans, events, and entities have typed maps with kind-specific keys tied to their identities. Effective defaults are present. `explicit_requirements` preserves whether a requirement was declared so a wire adapter can reproduce omission. |
| Attribute requirements | The closed union preserves bare levels and explained opt-in, recommended, or conditionally required levels, including explicitly empty explanations. Consumers that need only the category derive it without altering the stored requirement. Signal-level rules are separate. |
| Associations | Ordered `all_of` / `one_of` trees carry bound entity identities. An imported leaf records its original schema URL, and the target lives in `external_entities[owner][type]`, outside local name lookup. No wire index is an identity. |
| Refinements | Entries record the actual parent and effective result. For event fields, omitted means inherit; an explicitly empty association list clears it. Span names are validated against the final binding set; policy annotations merge by namespace. Refined IDs are distinct from their inherited base signal name. |
| Dependencies | `direct` records declared direct selections; `closure` includes owners needed to resolve bindings; `observed` is the known adjacency, not a guess. An omitted adjacency is unknown, not proof of a leaf. |

A local binding is scoped to this snapshot; an external binding is scoped to
its exact versioned schema URL. Stable external identity is **schema URL,
kind, identifier**. Look up by name only within the correct scope. For example,
a root `host` with `top.host.uid` cannot capture an imported metric's bound
`host` with `host.id`. Dependency resolution determines visibility; rendering
and packaging must not resolve names again from a flattened map.

## Boundaries

- CUE source and YAML import converge on the same declarations. The importer
  keeps occurrences long enough to reject duplicate IDs before indexing.
  Provider readers decode the external arrays and catalog indices into
  owner-qualified facts before CUE sees them.
- Packaging projects wire catalog indices and source-level optionality. Stats
  count the appropriate local or resolved view; materialized arrays for
  policy and docs project from the typed maps. Comparison evaluates two
  independent snapshots. It does not merge baseline constraints into head.
- Rust provides file, process, and protocol effects. Future live commands
  should consume a validated projection of this same model. OTLP samples,
  inferred suggestions, and diagnostics are separate data; they cannot
  rewrite semantic definitions while being checked.
- `resolvedRegistry` is a versioned **internal** contract, not a new public
  format or a replacement for Weaver's publication schema. Historical direct
  CUE expressions such as `output` remain compatibility projections. Do not
  introduce an alternate Rust, template, or policy-owned registry model.

The stock-only event parent upgrade fixture
(`test-event-parent-upgrade-oracle.sh`) covers a separate dependency rule:
Weaver resolves every inherited binding to its selected owner **before**
processing an event refinement's removals. A missing or excluded selected
member fails even for a slot the child intends to remove. A retained slot
also distinguishes owner from content: with the authored parent and the
old canonical definition loaded, unchanged examples follow the selected
version and the parent note override survives. With only the published
parent in that fixture, stock selects the same new owner but keeps the
old bound examples. A note explicitly equal to the old canonical note
is indistinguishable from an inherited note on the wire. An explicit empty
note publishes as absence in the fixture. With no old canonical comparison,
stock fills that absence with the new note; with the original available,
it remains distinct from the old nonempty note and stays absent.

`read-event-parent.sh PACKAGE_DIR BASE_EVENT_NAME` decodes a bounded
published event from local manifest and resolved files. It checks the
package identity, the single dependency and catalog references, then
returns the bound event and the original owner URL, not a declaration or
selected upgrade. It accepts only a base event with at least one binding,
all from the sole dependency; nonempty associations or unsupported row
fields are refused rather than discarded.

The current native external event refinement lane combines that snapshot
with `registry.event_parent`: pin the parent schema URL, the base event,
the selected member schema URL, and `original_evidence` (`available`
or `unavailable`). Supply the selected attribute snapshot using
`read-attribute-upgrade.sh --for-event-parent ORIGINAL SELECTED` when
the old canonical evidence is available, or
`read-attribute-upgrade.sh --for-event-parent-selected SELECTED` when
unavailable. The lane is limited to one parent and a strictly newer
same-major member from its sole upstream schema family. It validates
the entire upgraded parent before any child operations. Old owner and
bound values remain in the canonical snapshot; the published child uses
selected provenance and does not promote its parent to a locally listed
event. Named external refinement parents, mixed dependency modes, general
event imports and annotations remain outside this lane.

## Version mappings

`evolution.cue` is the initial pure mapping contract, not a deployment tool.
With independently vetted head and baseline registry snapshots, it validates
explicit, ascending URL pins within one schema family. For one-to-one
local metric renames it refuses changes to the mapped definition or
requirement presence. Both names must be unambiguous: the target must
be new and the source must not also exist in head. Supply:

```cue
evolutionMapping: {
    baseline: "https://example.test/schemas/1.0.0"
    head:     "https://example.test/schemas/1.1.0"
    mode:     "reversible"
    metric_renames: [{from: "demo.old", to: "demo.new"}]
}
```

Use `weaver registry diff --v2 --format json --cue-baseline-file old.cue
--cue-file new.cue --cue-evolution-map mapping.json` to export the plan.
The mapping file is one JSON object containing the fields above (without the
outer CUE `evolutionMapping` label). Add `--cue-evolution-record record.json`
to project a single `{"direction": "forward" | "reverse", "value": {...}}`
record with an envelope containing `schema_url`, `metric`, and `payload`.
With `-o DIR` the two modes produce `evolution-plan.json` or
`evolved-metric.json` without replacing an existing artifact. The host vets
each snapshot separately, then passes just the canonical values to an isolated
CUE evaluator. The mapping and the record are data only, and JSON numbers do
not cross a floating-point parser in the host. Neither mode performs a
deployment, writes a checkpoint, or modifies the registries.

Direct CUE invocations can include `evolution-from-registry.cue` alongside
their authored head to bind `evolutionHead` to its canonical registry.
The adapter contract emits `evolutionPlan` and, given a mapped record,
`evolvedMetric`. For a rename, it projects only metric name and schema URL and copies the
opaque JSON payload unchanged. Reversible plans derive the inverse and test
both directions, including representative data written after rollout.
`rollout_only` requires a stated reason and a checkpoint reference, emits
no inverse, and refuses reverse projection. The reference documents a
requirement; no checkpoint is created or validated by this pure adapter.
A distinct `histogram_coarsening` operation provides a tested incompatible
forward mapping. It is allowed only with `rollout_only` and replaces, rather
than combines with, `metric_renames`. It names an unchanged local histogram
in both vetted snapshots and explicitly pins the old and new bucket
boundaries. The new bounds must be a strictly smaller ordered subset of
the old ones. The adapter combines adjacent buckets, including the
overflow bucket where needed, without changing count, sum, extrema,
attributes, or interval identity. The scoped operation accepts up to 64 old
boundaries.

The scoped input is a nonempty delta point with explicit bounds,
string-valued attributes, and no exemplars. Both snapshots validate the
metric definition; the bounds are a separate contract for the observed
payload, not an assertion that Weaver or an OTLP pipeline enforces them.
For example, coarsening `[1, 2]` to `[2]` maps both `[2, 2, 1]` and
`[3, 1, 1]` counts to `[4, 1]`, even with equal sums and extrema.
Reverse projection rejects both mapped records and valid points written
after rollout. Restoring a pre-cutover checkpoint would omit those later
writes; it is recovery, not a lossless rollback. This is not a general
OTLP converter or registry compatibility checker.

The separate `integer_gauge_widening` value contract applies only to one
unchanged local signed gauge. The int32-to-int64 forward map is total over
the old range. The inverse accepts only new values in that explicit
range. `conditionally_reversible` requires a checkpoint reference, does
not emit an unconditional inverse, and always sets
`deployment_rollback_proven: false`. A release rollback additionally
requires complete, fenced evidence over post-cutover records or enforcing
the old bounds on all writers until the rollback window closes. This
pure adapter does not describe OTLP encoding, storage, or deployment.

## Extending the foundation

Add new semantics to the source types and the resolved contract together,
with a positive fixture, a failure case, and parity at the consuming
boundary. Preserve owner, field presence, and effective value as separate
facts where they matter. Keep unsupported data explicit rather than adding
untyped fields or inferring semantics from a renderer.

The initial contract covers the semantics already implemented, not all
upstream input. The following are foundation extensions, not new renderer or
CLI implementations. Use the pinned v2 types in `crates/weaver_semconv/src/v2`
and the actual resolver as the oracle for behavior, not only for shape.

| Extension | Data and acceptance boundary |
| --- | --- |
| Rich attributes | Scalar and array-valued examples are validated, including a list of array examples. Enums preserve member order, typed effective values and deprecation. Authored presence is recorded separately from the stock wire format, which cannot distinguish omitted from explicit equal-to-ID values. The nine template tags preserve parameter types independently of examples, including opaque assignment strings. The v2 `any` and template example domain is distinct from annotations and the recursive OTLP runtime envelope. |
| Attribute groups | Local public/internal group declarations and ordered metric inclusions retain their original edges alongside expanded uses. Internal groups do not publish; dependency exclusion propagates across internal wrappers, retaining the excluded source. Local metric consumers and a single pinned external public group are covered, including a bounded same-major upgrade of that group’s transitive attribute provider. Other transitive layouts and non-metric consumers are not yet supported. |
| Imports | Retain direct dependencies, observed adjacency, and visibility as different facts. Generalize owner-qualified targets across kinds, not by flattening imported definitions by name. Test same-name owners, diamond paths and unavailable required evidence. |
| Refinements | Resolve a kind-qualified parent, explicit field operations, and an effective result. Preserve omit, override, clear, and remove where the upstream type permits them. Generate base refinements at the wire boundary; do not treat them as independently authored refinements or telemetry-observable identities. Local metric refinements preserve ordered declarations, overlay inherited slots without rebinding, and validate removals before applying changes. Local event refinements preserve the parent telemetry name and distinguish authored metadata overrides from inheritance. Event deprecation targets are typed: a base event can target only a base event; a refinement can also target a sibling refinement. Local event attribute refinements can overlay inherited slots, add references or local groups, and remove non-required inherited attributes. A local group with no authored requirement preserves the inherited level; publication materializes the default, so stock readback of that group can replace the inherited level. Native external group refinement, external event rename targets, and annotation overlays are not covered. |
| Runtime and compatibility | Use versioned projections from the same model. Keep telemetry observations, compatibility findings and rendering options outside the registry. Prove one bound attribute and its effective requirement mean the same thing in the package, report, and live consumer before retiring the old resolver. |

For evolution, record a typed, versioned mapping and its representable
domain. Array support is an example of asymmetric reader compatibility:
the new reader can still represent old scalar data, but the old scalar-only
reader cannot represent newly written arrays. Do not flatten or drop those
arrays to simulate rollback. Reader compatibility is separate from whether a
registry's evolution policy permits changing an existing scalar attribute
to an array. Require two round trips for a reversible mapping; for
forward-only cutover, require validation and a checkpoint for recovery, not
a pretend inverse. `MIGRATION.md` tracks the remaining release gates.

Inspect a local snapshot with:

```sh
cue export cue-native/registry.cue cue-native/testdata/entities/registry.cue \
  -e resolvedRegistry
```

`test-resolved-model.sh` checks resolved data and its wire projection.
`test-imported-entity-associations.sh` checks the original owner in the
shared model and stock package parity for the same-name entity case.

## Example representability

The v2 `any` and template examples support scalar values, flat lists, and
homogeneous nested scalar arrays. A stock reader promotes mixed numeric-only
lists to doubles and treats explicit `null` as absence. The CUE model rejects
those cases as well as maps and mixed-type nested arrays. Template assignment
strings stay opaque. Parity tests cover representative binary64 values, not
arbitrary-decimal or signed-zero fidelity. This is not OTLP runtime support.

## Local attribute group resolution

The model expands group references first, rejects overlapping inherited
attributes, and then applies direct attribute overrides field by field.
An omitted override inherits; it does not reset an inherited requirement or
example. Unknown references and cycles are errors. Public groups project to
catalog-indexed wire records and materialized data; internal groups may
contribute bindings without appearing in either. An excluded public group
remains in its own package with its exclusion annotation; a non-excluded
public consumer cannot use it, even through internal wrappers. This slice
covers local group targets in other groups and metrics only, with at most
seven inclusion edges on any path from the consumer.


## Local metric refinements

An authored refinement ID is separate from the metric name carried on the
wire. For a local base parent, a group or inline reference overlays an
existing attribute binding but resolves a new binding only for an absent
key. An omitted field retains its parent's value. The model rejects repeated
removals, removals of required or non-inherited bindings, and removal plus
re-inclusion through either a group or an inline reference. Validation is
independent of entry order. Publication uses the parent's authored
requirement presence, not its effective default.

One additional local refinement can inherit from a refinement above it.
Both use the immediate effective parent for bindings and metadata, while
the embedded metric name stays the base name. For example, a child cannot
remove a key promoted to required by its parent, nor remove a key already
absent from that parent. Resolution does not depend on declaration order.
Cycles, more than two refinement levels, and external parents fail closed;
runtime matching of these refinements is not qualified here.


## Local span names and refinements

The authored name specification (including template order and optional
parsed input) is separate from the resolved form. CUE derives the ordered
literal and attribute parts from each string and verifies any supplied
parts and attribute list. Repeated placeholders remain repeated in the
parts and contribute just one key to the required-attribute list.

A local span refinement keeps its authored declaration and its resolved
parent type. It uses the same attribute overlay and removal rules as
metric refinements, and preserves an explicit `sampling_relevant: false`.
An omitted name inherits; a supplied name replaces the whole specification.
The effective name is validated after removals, group inclusions, and
inline overrides. A removed optional key can therefore invalidate the
inherited template, and a new group binding can satisfy a replacement
template. Packaging indexes the refinement's own effective rows rather
than copying its parent's indices. The stock-package oracle covers both positive and
negative cases. Dependency-sourced parents and additional refinement
metadata remain outside this scope.

## Local span links

Links target concrete local span definitions, not refinement IDs or other
signal kinds. The model preserves link order and attribute use order, and
keeps authored links separately from effective bindings. Link attributes have
their own requirement and catalog row and cannot declare sampling relevance.
A refinement inherits links unchanged: a link binding cannot satisfy a
span-name placeholder after the span-level binding is removed. The package
preserves links, while the stock-compatible Forge materialized projection
omits them. Dependency-sourced links and arbitrary link annotations are
not covered.

## Local entity refinements

A refinement publishes its normalized ID separately from its embedded base
entity type. Local association targets can name that normalized refinement
ID. Stock Weaver v0.29.0 refuses the authored `entity.`-prefixed ID in an
association, even though the prefix is accepted in authored refinement IDs
and parent references. The canonical model preserves the authored ID.

An identifying patch may replace metadata on an existing component but not
change which keys identify the entity. Description changes can patch, add, or
remove descriptive bindings under the normal removal rules, never promote or
demote identity keys. The package projects separate catalog rows for
refined metadata and leaves the base unchanged. This scope excludes
dependency parents, refinement chains, arbitrary annotations, and additional
Forge/stats/diff parity for explicit entity refinements.

## Pinned external public groups

The group reader takes an explicit local package directory and group ID.
By default it admits only dependency-free packages. A leaf catalog row
belongs to the package, not the consumer. The group and schema URL must
match the consumer pin. Missing, excluded, or malformed groups fail closed.

The explicit transitive path uses `read-group-provider.sh --transitive`
and `read-attribute-upgrade.sh --for-group`, with
`registry.group_attribute_upgrade` pinning the selected schema URL.
It requires one group package with one declared and observed member schema,
every used row explicitly sourced from that schema, and separate local
attribute-only snapshots for the original and selected versions. Selection
must advance the same schema family and major version. The shared model
retains the original group-to-member edge as observed evidence; the wire
closure contains the group and selected member schema, not the old member.

When the consumer already binds the same key, the group overlays the
requirement without rebinding. The existing type, provenance, and examples
remain unless an authored inline patch changes an overridable field.
An unbound slot selects the new definition and owner, preserving overrides
relative to the old definition. Missing or excluded members are rejected
when a slot needs the selected definition, not when an existing local
slot only needs its requirement. This transitive path covers direct metric
and local metric refinement consumers, without local group wrappers,
other dependency modes, deprecated member definitions, arbitrary
annotations, or dynamic dependency fetching.

`test-group-upgrade-oracle.sh` also pins stock v0.29.0 behavior for
arbitrary member annotations, which the native reader still refuses. If the
bound map equals the old base, stock uses the exact new base map. Otherwise
it overlays the entire old bound map onto the new base: objects merge
recursively; arrays and scalar values are replaced. One authored owner
override can preserve an old inherited region and array while adding new
keys. This is a stock compatibility rule, not a recovery of authored
leaf-level intent.

## Named published event refinement parents

This bounded lane selects a refinement by its publication ID, not by the
embedded base event name. It never adds the parent to the consumer's base
event registry. Stock Weaver's wildcard event imports enumerate base events
only; named lookup and wildcard enumeration are not interchangeable.

Read an exact snapshot with `read-event-refinement.sh PACKAGE_DIR REFINEMENT_ID`.
Its explicit signal requirement, binding order, and resolved values are
separate from the published ID and owner. `registry.event_refinement_parent`
pins the provider schema and ID; the model checks both before use. This lane
supports one dependency-free provider, owner-local bindings in canonical key
order, and no simultaneous dependency modes or external associations. It
does not implement native wildcard event selection.
