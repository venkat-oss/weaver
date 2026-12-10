# Bounded mixed-kind relay selectors

Use this lane to import base metrics and base events from two to four staged
published relays, at most two per kind. Each relay must have one
dependency-free leaf and offer only metrics or only events; both kinds must
be represented. Leaves must be disjoint except for one mixed pair of exactly
two relays pointing to the same leaf.
This does not discover packages or resolve an arbitrary graph.

Use `read-mixed-relay.sh metrics METRIC_RELAY_PACKAGE METRIC_LEAF_PACKAGE` and
`read-mixed-relay.sh events EVENT_RELAY_PACKAGE EVENT_LEAF_PACKAGE` to read the
published wire pairs. A reader rejects an opposite-kind offer or data that
disagrees with the owning leaf. Treat the generated catalogs as staged evidence;
do not edit them or use them as a replacement for authenticated package transport.

Supply the catalogs under `dependencyInputs.mixedRelayCatalogs` in a CUE input,
keyed by their relay `schema_url`. CUE requires every key to match the authored
provider pins. The root input can use:

```cue
package registry

publication: {
    schema_url: "https://graphs.example/root/1.0.0"
    stability: "stable"
}
registry: mixed_relay_selectors: {
    providers: [
        "https://graphs.example/relay-m/1.0.0",
        "https://graphs.example/relay-e/1.0.0",
    ]
    metrics: ["lab.counter.*"]
    events:  ["lab.event.*"]
}
```

Run `weaver registry package --v2 --cue-file root.cue --cue-file catalogs.cue
--skip-policies --resolved-registry-uri resolved.yaml -o output` to package the
selected signals without running policies. The manifest preserves direct pin
order. The resolved artifact indexes the closure and records each signal's
original owning leaf. Name matching uses separate metric and event namespaces;
unmatched patterns are reported once per authored occurrence. A selected name
offered by two leaves in the same namespace is rejected even when the payloads
agree. Unselected rivals do not block unrelated imports. The same attribute key can
have distinct types, values and owners across different signals without
unifying those definitions. The four-relay qualification verifies this in both
direct pin orders without treating wire catalog indices as stable identities.

The two-relay shared leaf has one owner for each common attribute key.
Every staged use of a common key must agree on the complete definition;
its per-signal binding requirement may differ. Publication reuses one
owner-qualified catalog row without making the attribute a new root declaration.
The opposite-kind pair and both pin orders are covered by
`test-mixed-relay-shared-leaf.sh`, including disagreement, wrong owner and
relay-as-leaf refusals.

The lane rejects other dependency modes in the same root. It does not qualify
mixed-kind offers on a single relay, multi-hop leaves, version supersession, or
mixed catalogs with entity associations.

## Unequal-depth shared leaf

The separate staged witness from `read-shared-leaf-diamond.sh ROOT
short-first|long-first LEAF MIDDLE SHORT LONG` verifies exactly two routes
to one owner: short → leaf and long → middle → leaf. It supports one
base metric, with up to two scalar attributes defined by the same leaf.
The binding levels and the exact catalog rows must agree on every route. Each relay's wire dependency index must name the original
leaf for both the metric and the attribute; the resulting attribute is
visible on the bound metric, not exported as a new root definition. Root
publication remaps both owner indices to its own wire dependency list.
Different owners or same-key payloads that disagree are not interchangeable.

Run `WEAVER_DIAMOND_NATIVE_TEST=1 cue-native/test-shared-leaf-diamond-attribute.sh`
with pinned stock Weaver and a rebuilt candidate to verify both direct
orders, stock manifest and resolved wire, binding provenance, and refusal
before publication. The corresponding `test-shared-leaf-diamond-two-attributes.sh`
checks the two-binding boundary. Arbitrary paths, wider catalogs, attach-time
overrides, and package discovery are not qualified by this witness.
