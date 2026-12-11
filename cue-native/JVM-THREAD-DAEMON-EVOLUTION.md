# JVM thread-count evolution: a bounded inverse

OpenTelemetry SemConv 1.23.0 scoped its `thread.daemon` to
`jvm.thread.daemon` boolean rename to `jvm.thread.count`. The same release
added a recommended `jvm.thread.state` dimension to that metric. Thus
independently authored head records without state can be converted back
within this projection. Records that carry state have no lossless inverse
in the 1.22.0 projection; dropping the dimension is not rollback.

The self-contained `fixtures/jvm-thread-daemon-evolution.json` retains four
original excerpts: the 1.22.0 thread definition and metric declaration,
the 1.23.0 metric declaration, and the 1.23.0 authored rename. The fixture
records each source's URL, license URL, full byte SHA-256 and excerpt
SHA-256. Only the sparse catalog needed to check the mapping is resolved
through `#ResolvedRegistry`; adding unrelated signals or dependencies is
not supported. The fixture test projects the old definitions using the
required current `development` stability marker; it checks the historical
closed enum flag but does not model general V1 enum openness or accept
state-bearing inputs.

The pure CUE operation joins the shared `#RegistryEvolution` authority.
It requires the metric, instrument, unit, boolean binding, authored scope,
and exact new state declaration shape. The test exercises omitted daemon,
explicit false/true, an exact count above 2^53, and independent head data.
It rejects real state values on reverse in both checked and direct export,
wrong-era or unrelated fields, types, other metrics, and incompatible
binding requirements. No Rust record route, wire/OTLP support, cohort
rollback, aggregation, or whole-release migration is claimed. A checkpoint
is for recovery only and does not reconstruct post-cutover state values.
