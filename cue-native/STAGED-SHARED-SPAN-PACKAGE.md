# A shared span over unequal authored routes

`cue-native/package-staged-shared-span.sh OUTPUT ROOT_MANIFEST.yaml
ROOT_IMPORTS.yaml LONG SHORT BRIDGE LEAF` accepts one import-only V2 root
with exactly one named base span. The four package directories, supplied in
any physical order, contain independent manifest and resolved wire pairs.

The typed local graph must have two direct branches. One directly depends on
the exact defining leaf, and the other depends on a relay which depends on
that same leaf. Both direct branches must actually offer the span from that
identical owner; a wire-only historical path, equal payload at a different
owner, or absent witness is not enough. The existing staged owner and same-ID
alias checks compare independently supplied rows before the shared
`#ResolvedRegistry` publishes the single canonical span and wire alias.
No extra local definition or second symbol is admitted.

The test runs pinned stock on both authored direct orders and compares both
complete decoded artifacts. It checks one catalog row with its original owner,
separate explicit and binding requirements, sampling and the exact integer
`9007199254740993`, and downstream stock consumption of the native publication.
Forged requirements or payload, missing package and no-clobber are tested.
Stock succeeds with one exposing branch; this narrower two-witness adapter
explicitly refuses that configuration, not because it is invalid in stock.

This is an explicit, local, staged shell lane, not new normal CLI behavior,
remote resolution, general strict YAML parser equivalence, or validation of
all unrelated provider payloads.
