# Offline scope-owned OTLP metrics evolution proof

This held comparison lives beside the original context-only fixtures. It is not
a receiver option, a serializing/writing migration, a live fallback, a registry
rollout proof, or an extension of the historical role adapter.

## Wire and host boundary

The exact checkout's collector metrics proto/stub uses repeated
`ExportMetricsServiceRequest.resource_metrics = 1`. In `ResourceMetrics`,
`resource = 1`, `scope_metrics = 2`, and `schema_url = 3`. That URL governs
the **resource**, not its children. In each `ScopeMetrics`, `scope = 1`,
`metrics = 2`, and `schema_url = 3`. That URL governs that scope and its
metrics. These facts come from the vendored proto and the checked-in Prost
stubs selected by `src/registry/otlp/mod.rs`; they are not inferred from a
newer OTLP version or from `EntityRef.schema_url`.

The compiled-source path `otlp_ingester.rs::fill_buffer_from_request` creates
a shared resource sample from attributes and does not thread the resource URL
into the sample model. It passes each scope URL independently to
`conversion.rs::otlp_instrumentation_scope_to_sample`. In that converter an
empty URL is absent, while a known nonempty URL can exist without an
InstrumentationScope message. The sample metric keeps resource/scope
references in-process, but omits them from serialized sample JSON.
Therefore flattened live-check output cannot reconstruct the original
parent/resource schema reliably. Capture a future plan's context **before**
that flattening, not by deriving a URL from sample order or ancestry.

## Scoped behavior

The synthetic batch has two resources, both at resource schema A but with
different service identities. Within the first resource, two scopes have
identical instrumentation fields but explicit schema A and B; their common
source metric name is mapped to distinct schema/name targets. A third
scope has B declared with no InstrumentationScope object. The second
resource has another A scope. The plan preserves original resource/schema
identity, optional scope-object presence, grouping and occurrence order,
and point values including signed precision beyond 2^53. Reversing one
known scope's selected URL changes only its target mapping. Replacing
the final scope with an empty, absent, or unknown URL invalidates the
**entire** plan even though earlier scopes have valid mappings and the
resource still declares A. No scope inherits a schema from any resource
or nearby scope. Extra semantics such as entity refs, point flags or a
different source metric are outside the closed proof and fail.

Run with the pinned stock and CUE tool directory:

    python3 cue-native/qualify-otlp-schema-context-plan.py /path/to/pinned-bin

This uses a bounded encode/decode probe with field numbers checked against
the exact sources, actual CUE vet/export, and actual pinned stock
`registry live-check` on **local sample files** only. Stock validates the
observable typed fields, including empty-vs-nonempty scope URL and exact
integer values, not raw grouping, resource schema URLs, receiver behavior,
synthetic mapping semantics, or transport parity. No listener or external
request is used.
