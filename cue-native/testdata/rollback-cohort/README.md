# Declared frozen-cohort inverse assessment

`evolution-cohort.cue` is an optional pure CUE evidence contract for the
int32-to-int64 gauge plan in `evolution.cue`. It does not acquire a fence, read
a log, or perform a rollback. Load `registry.cue`, `evolution.cue`, `evolution-from-registry.cue`,
`evolution-cohort.cue`, the pinned evolution plan inputs, and a
`rollbackInventory` and `rollbackScans` assertion. Export
`rollbackCohortAssessment`. The test script provides concrete input examples.

- The asserted authoritative inventory names every partition of a **dedicated
  single-gauge append-only log** for the cutover. Each names its generation
  and frozen half-open post-cutover offset window. Scans must name the same
  partition set, generations, release pins, cutover, fence epoch and snapshot.
- Each offset in every asserted window must occur exactly once, in order;
  empty windows still need an explicit scan. Each row must be the correct
  metric under the head schema and fit the old gauge payload contract.
  The sample bounds the inventory to 32 partitions and 256 rows per window.
- The result covers the **declared cohort only**. Identifiers and a declared
  all-writer fence do not authenticate or establish that inventory's
  completeness. A paired fabricated inventory and scan can agree while
  omitting a real partition; the test demonstrates this and confirms that
  neither `external_evidence_authenticated` nor
  `deployment_rollback_proven` can become true. Supply assertions as data
  decoded by a trusted host, not as arbitrary CUE source that could extend
  the evaluation program.

An operational adapter would have to establish complete inventory and topology
generation **independently** from scans, authenticate their origins, and hold
the same all-writer fence through the final read and cutover. It would also
need to account for in-flight writes, retention, and partition reassignments,
and preserve or migrate all required data. An alternative is enforcing the
old value range on every write/load path until the rollback window closes.
This fixture proves neither; no live evidence was acquired.
