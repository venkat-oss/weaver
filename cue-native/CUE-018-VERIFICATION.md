# Verifying the CUE 0.18 migration

CUE 0.18.0 is both the pinned executable and the language version of the
canonical registry. The executable version alone does not establish the
language version of an individual CUE file. Author current specs using
`@version(v0.18.0)`.
This migration does not change Weaver's default authoring path or wire format.

## Source checks

Use the pinned CUE and stock Weaver 0.29.0, not an arbitrary executable on
`PATH`. The commands below check source and shell entry points; they do not
verify a newly compiled Weaver executable.

| Scope | Checks | What they cover |
| --- | --- | --- |
| Language boundary and canonical model | `verify-cue-018.sh`, `test.sh`, `test-resolved-model.sh` | Product version markers, concrete canonical validation, upstream projection and invalid-registry checks. |
| Import and package | `test-import-v2.sh`, `test-package.sh`, `test-native-directory-maturity.sh --direct` | Stock parity and readback, deterministic package serialization, manifest presence, duplicate/invalid inputs, and output protection. |
| Providers and readback | `test-event-refinement-reader.sh`, `test-private-entity-visibility.sh`, `test-published-metric-span-readback.sh`, `WEAVER_ATTRIBUTE_BRANCH_CUE_ONLY=1 test-attribute-provider-shared-leaf.sh` | Owner-qualified or private rows, zero-output refusal, and stock-backed comparison. |
| Relay | `test-mixed-relay-reader.sh --projection-only` | Exact metric and event provider checks, opposite-kind refusal, and integers above JavaScript's safe range. |
| Archived V1 input | `test-v1-event-body-refusal-boundary.sh`, `test-v1-obsoleted-entity-demotion.sh`, `qualify-v1-resource-carrier-preview.py` | Refusal at stable source pointers, stock deprecation readback, and preservation of authored distinctions. The first two require the pinned SemConv fixture. |
| Policy and statistics | `test-policy.sh`, `test-stats.sh` | Stock findings parity and byte-for-byte text stats. |
| Context and rendering | `qualify-cue-otlp-context-plan.py`, `qualify-otlp-schema-context-plan.py TOOLS_DIRECTORY`, `WEAVER_TEXT_ORACLE_ONLY=1 test-local-text-markdown.sh` | Pinned stock comparison, schema and scope preservation/refusals, and direct CUE text output. The first context qualifier uses a local loopback listener. |

The marker guard covers top-level product specs and built-in profiles, not
testdata or user input files. Run these scripts from the repository root with
the `cue-native/` path prefix. For example:

```sh
CUE=/path/to/cue cue-native/verify-cue-018.sh
CUE=/path/to/cue WEAVER=/path/to/stock/weaver cue-native/test-package.sh
```

## Compiled verification is separate

Rebuild Weaver from the exact migrated source before running CLI tests.
Some Rust entry points embed CUE at build time, so using an older executable
with a new checkout does not exercise the migrated contracts. Stock Weaver is
the oracle, not the migrated candidate. Likewise, a CUE-only test does not
count as a native Bazel run or a compiled CLI pass.
