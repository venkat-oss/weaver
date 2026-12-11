# Scoped composition of two metric renames

The existing composed evolution route now accepts two reversible single-metric
renames. It requires explicit `--cue-evolution-direction forward` or `reverse`
with the existing intermediate snapshot and two mapping files. Each edge uses
the same resolved middle snapshot instance. Both edge maps must be inverses
within their singleton domains, the intermediate metric name must match,
and all three names must be distinct. Span mappings and independently
prepared plans are not new CLI inputs.

The qualification uses the pinned SemConv 1.21 and 1.22 mappings for
`process.runtime.jvm.cpu.utilization` → `process.runtime.jvm.cpu.recent_utilization`
→ `jvm.cpu.recent_utilization`. The three declarations are scoped fixtures
with the pinned current metric metadata and explicit requirement presence;
they aren't historical full-release registries. CUE admits only renames
that preserve the full resolved declaration and requirement presence, then
transforms the exact same intermediate records in the opposite order on
reverse. An independent post-rollout batch proves both occurrences, order,
and a timestamp above 2^53 survive. This establishes an inverse for admitted
records, not a deployment rollback guarantee or OTLP transport claim.

The pinned direct test runs with `WEAVER_SEMCONV_V140`. Set
`WEAVER_COMPOSED_JVM_CLI=1` and `WEAVER_CLI` to exercise the compiled CLI's
explicit direction and atomic writer controls as well.
