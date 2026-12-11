# Bounded OpenTelemetry RPC request-metadata rollout

The common `#RegistryEvolution` plan can describe the exact 1.38.0 → 1.39.0
RPC request-metadata fan-in as `rollout_only`, with no inverse. This is a
data projection, not a full-release conversion. In the real releases the
two obsolete definitions are retained as explicitly renamed aliases.

The tracked `fixtures/rpc-metadata-evolution.json` fixture contains exactly five
declarations and two mapping entries. `test-rpc-metadata-evolution.sh` resolves
catalog slices from verbatim parsed rows taken from the active
[1.38.0 model][old], active [1.39.0 model][new], and
[1.39.0 deprecated registry][deprecated]. The mapping comes from the
[1.39.0 schema file][schema], which also contains changes not covered here.
The test checks the tracked fixture hash and the compact SHA-256 of each
row (UTF-8 JSON, sorted keys, no insignificant whitespace). Each upstream
file has its original URL, full byte SHA-256, and tagged Apache-2.0 license
URL recorded in the fixture. The declaration text is from the OpenTelemetry
Authors; the excerpt omits unrelated attributes and schema changes.

Run `cue-native/test-rpc-metadata-evolution.sh` without network access or
extra fixtures (set `CUE` if needed). To independently reproduce the source
audit, pass an optional directory containing the four untouched originals,
named by tag plus repository path (each slash replaced with an underscore).
The audit verifies full file hashes and re-extracts and compares all rows and
the target schema URL, without fetching anything itself.

Both snapshots are checked as `#ResolvedRegistry` in the same evolution
authority as metrics and code locations. The bounded lane permits only the
two legacy active templates, the new active template, and the two renamed
head aliases, all with type `template[string[]]`. No used signals, imports,
or other catalog changes are admitted.

The pure CUE record export rewrites an admitted legacy request-metadata
prefix while preserving suffix, row order, array order, and array values.
Two rows converging on the same concrete key are rejected even if their
values match. Independently authored new-only attributes cannot be reversed
by guessing the old prefix. A pre-rollout checkpoint may permit recovery of
older data, but it is not a lossless rollback for writes after cutover. No
generic telemetry handler, CLI record dispatch, or whole-span rewrite is
provided. The Rust host does not support this record kind.

[old]: https://github.com/open-telemetry/semantic-conventions/blob/v1.38.0/model/rpc/registry.yaml
[new]: https://github.com/open-telemetry/semantic-conventions/blob/v1.39.0/model/rpc/registry.yaml
[deprecated]: https://github.com/open-telemetry/semantic-conventions/blob/v1.39.0/model/rpc/deprecated/registry-deprecated.yaml
[schema]: https://github.com/open-telemetry/semantic-conventions/blob/v1.39.0/schemas/1.39.0
