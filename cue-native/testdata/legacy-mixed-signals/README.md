# Mixed V1/V2 plain spans and events

The mixed importer accepts base V1 spans with an explicit kind and attribute
references, and base V1 events with an explicit name and attribute references.
A V1 span strips one leading `span.` from its group ID for its canonical type;
its legacy string name is a note, even when it contains braces. A missing V1
span name serializes as an empty name object. The mixed V2 span subset instead
requires a nonempty naming note. A V1 event's canonical identity is its
`name`, not its group ID. The type and name namespaces remain separate from
metric names.

The fixture qualifies published package and stock downstream refinement parity,
including authored requirement presence, explicit span sampling flags, and
bound attribute provenance. Stock mixed resolution can emit ambiguous
same-kind canonical identities with `CollidingV2SignalId`; the native by-name
model refuses both normalized span collisions and same-name event collisions.

Publication uses the canonical producer's deterministic identity order.
Stock mixed resolution can order its event rows by legacy group ID instead,
so the fixture does not imply arbitrary legacy wire-list order equivalence.
The optional input sidecar retains authored file and declaration order.
Extends, event bodies, prefixes, span templates and links are not supported
through this mixed lane; the native V2 importer is independent.
