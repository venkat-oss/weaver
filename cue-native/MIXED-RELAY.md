# Bounded mixed-kind relay selectors

Use this lane to import base metrics and base events from two or three staged
published relays. Each relay must have one distinct dependency-free leaf and
offer only metrics or only events; the set of relays must offer both kinds.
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
agree. Unselected rivals do not block unrelated imports.

The lane rejects other dependency modes in the same root. It does not qualify
mixed-kind offers on a single relay, multi-hop leaves, version supersession, or
mixed catalogs with entity associations.
