# Publish one named metric and span from the same staged diamond

`cue-native/package-staged-paired.sh OUTPUT_DIR ROOT_MANIFEST.yaml
ROOT_IMPORTS.yaml PACKAGE_A PACKAGE_B PACKAGE_OLD PACKAGE_NEW [PAIRED_RELAY]` packages
one exact base metric and one exact base span. It accepts an import-only
V2 root; no wildcard, extra declaration, or stock-generated root is input.

The same authored dependency graph proves both signals and their exact
selected provider. CUE rereads each defining, exposing, and selected
same-ID alias as applicable, rejecting a missing winner instead of using a
superseded payload. The shared `#ResolvedRegistry` keeps each signal's
requirement presence and owner. Publication reuses the common catalog
projector, so an identical selected attribute appears once even with
different signal binding requirements. Span ordering is retained as before.
The current metric publisher accepts only the canonical sorted order and
rejects anything else rather than silently rewriting it.

The checked-in test compares both files with the pristine stock diamond
and a derived provider that exercises a shared exact binding. A downstream
stock registry consumes both derived outputs via local overrides. Negative
controls verify alias tampering, missing winning symbol, wildcard and
non-import input, and preserving a pre-existing package.

The shell stages only local explicit provider pairs, without fetching or
policy evaluation. It uses the staged-diamond shell's CUE YAML decoder,
not the separately strict Rust ingress, and does not alter CLI flags.


## Strict Rust CLI entry point

```sh
weaver registry package --v2 --skip-policies --staged-paired-request request.json \
  --resolved-registry-uri resolved.yaml -o OUTPUT
```

The request has the same shape as [staged span publication](STAGED-SPAN-PACKAGE.md):
`root_manifest`, `root_definition`, and exactly four manifest/wire
`providers` pairs. Strict YAML preflight and the artifact path rules apply
to all inputs. Neither ordinary registry discovery, the native V1 directory
route, nor another staged request may be combined with this workflow.
It shares the CUE proof handoff, preserving exact JSON numbers, and canonical
no-clobber publisher with the span route. The authored input still describes
a single exact metric and span, not arbitrary selectors or graph shapes.


## One additional witnessed hop on the selected route

The optional fifth package admits one extra independently supplied relay
only on the route to the selected leaf. Its authored manifest must declare
that leaf; its wire closure alone does not establish the edge. For each
requested symbol offered by the outer branch through that relay, the relay
has to expose the exact same typed base and same-ID alias snapshot as the
selected leaf, including owner, binding order, and requirement presence.
A base-only historical readback is not publication evidence: both the
intermediate relay and independently selected defining package must have an
actual same-ID alias that agrees with the corresponding base row. No mapping
between refinement IDs, exact owner URLs, or alias upgrades is inferred.
Stock's order-sensitive scheme-alias case remains outside the strict graph.
The ordinary old route still leads straight to its independent leaf. Extra
hops, a relay on the superseded route, forged payloads, and a relay that
witnesses neither requested symbol are outside this scoped lane.

`test-staged-paired-relay.sh` inserts precisely one selected relay into the
stock compatible-version diamond and independently packages its five
providers. It compares both complete outputs with pinned stock in both
authored root orders, reads back through a downstream stock consumer, and
checks that missing/forged relay evidence or a wire-only edge cannot
publish or replace output.
