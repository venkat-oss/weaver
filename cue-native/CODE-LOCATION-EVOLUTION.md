# Bounded compound code-location evolution

This scoped operation extends the existing `#RegistryEvolution`
discriminator. It is not a parsed OTLP span,
full OpenTelemetry schema converter, or evidence that a deployment can roll
back. It is an exact key migration over the admitted typed fixture envelope.

The test extracts the untouched four-key code-location block from
`schemas/1.30.0` in pinned SemConv
`7fe537301d17919af7d7eb65b32e9be35da2c497`; all four target types and
the unaffected `code.stacktrace` string are checked from the pinned current
code registry. The old input domain is deliberately the declared same scalar
types, not inferred compatibility for arbitrary older producers. The operation
applies the four name changes simultaneously in original attribute order:

- `code.function` → `code.function.name`
- `code.filepath` → `code.file.path`
- `code.lineno` → `code.line.number`
- `code.column` → `code.column.number`

The fixture envelope retains trace/span identity, exact unsigned integer
nanosecond value, and exact string or signed int64 values; no wire-codec,
timestamp conversion, or temporal semantics are asserted. In each direction
the input version, allowed key set, mapping completeness, endpoint uniqueness,
type shape, attribute order, and disjoint names are enforced explicitly. Only
the four mapped pairs and `code.stacktrace` are admitted. Other attributes,
including those on unrelated schema changes from the same release, are refused
rather than mislabeled as migrated. Opposite-era keys fail even when they do
not collide with a selected row. Duplicate keys are never coalesced.

The common authority takes the two validated resolved catalog snapshots and
one `span_attribute_rename` mapping. Only the four named local/visible
catalog keys may change apart from schema URL; declarations must match exactly
under the rename. Scoped catalogs contain no bound signals; the test's
unchanged metric anchor has no attributes. Unrelated full-release changes
remain outside this draft, and metric batch/cohort consumers explicitly
refuse the operation. The existing metric record and report formats are
unmodified; the new closed plan operation identifies the scoped record domain.

The inverse handles both converted records and independently authored newer
records that still satisfy the exact inverse domain. A typed reverse operation
does not prove that all records in a deployed cohort meet that domain or that
external windows/consumers remain rollback-safe. The test additionally
exercises endpoints above 2^53 and the signed and unsigned integer ranges.

An authentic arbitrary-mapping negative comes from `schemas/1.39.0`:
`rpc.connect_rpc.request.metadata` and `rpc.grpc.request.metadata` both
map to `rpc.request.metadata`. Their original identity is not determined
by the new key. The reusable rename guard refuses that fan-in (also refuses
cycles and overlapping namespaces). There is no arbitrary choice of reverse
source and no generic RPC forward migration in this slice.

The optional CLI route uses the existing `registry diff --v2 --format json`
and its `--cue-evolution-record` JSON file. Add a top-level
`"kind": "span_attribute_rename"` alongside `direction` and `value`.
CUE validates the entire tagged envelope and the selected mapping before
the host writes output. An untagged record keeps the existing metric route;
an unknown tag, a span-shaped untagged payload, or unexpected envelope field
is refused. File output is a single atomically published, no-clobber
`evolved-span.json`. This is not OTLP codec support or deployment rollback.
