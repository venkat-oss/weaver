# One exact additive opt-in metric binding

This bounded CUE-only operation takes two validated local registry snapshots
and a versioned `metric_opt_in_binding_addition` mapping. It admits one new
string definition and one new opt-in binding on a retained histogram, not a
default value, general optional field conversion, or a claim about arbitrary
OTLP. The unchanged catalogs, metric shape and requirement presence,
unaffected bindings and sibling metrics must remain exactly equal. The
comparison protects the declared footprint; a second (even separately
valid) semantic change is refused.

The authentic SemConv 1.32.0→1.33.0 fixture adds `jvm.gc.cause` to
`jvm.gc.duration`. The source test keeps only the pinned declarations and
their existing bindings, an unchanged sibling, and the added string
attribute. The fixture records exact upstream URLs, file SHA-256 hashes,
excerpt hashes and tagged Apache-2.0 license links. The released source
delta supplies the evidence for the scoped mapping; the proof does not
assert release-wide adjacency or that a release schema file listed a
separate wire migration rule for an opt-in field.

An admitted old delta histogram point may go forward with no invented
cause. An independently authored head point may go backward only if the
cause key is absent. The string `""` is still a present value and is refused,
as are unknown fields, wrong-era schema pins, other metric names, null
and incorrect types. The operation preserves the typed payload exactly,
including counts, time, existing attributes and their values; it never
removes a label or re-aggregates a series.

The report is conditional, with no total inverse, and requires an explicit
reason and checkpoint. There is no Rust record or batch route. A checkpoint
is recovery, and neither inverse-domain checking nor a round trip says
anything about live reader behavior or a writer fence.
