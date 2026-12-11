# V1 event stability

The mixed importer accepts `release_candidate` on authored V1 events and
private legacy `registry.*` wrappers. Event stability is preserved in the
canonical CUE model and in both base-event and refinement rows on the V2
wire. Private wrapper metadata stays source-only. Other V1 group grammars
are unchanged.

The pristine feature-flag fixture from Semantic Conventions v1.40.0 keeps
its original `any` value binding, ordered enum values, and explained
requirements. The test compares complete stock/native package data after
dereferencing catalog indices and compares the authored sidecar separately.
Omitting the error attribute registry refuses the event.

This does not add V1 event body conversion. Stock validates V1 event bodies
but omits them in V2 output, so an unrepresentable body still refuses rather
than being silently dropped.
