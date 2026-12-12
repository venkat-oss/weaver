# Entity binding stability exceptions

With an explicit CUE policy enabling signal_binding_stability, an entity
can exempt its own lower-stability identity and description bindings
using this authored V2 annotation:

```yaml
annotations:
  stability:
    policy_exceptions: [entity_lower_stability_attribute]
```

This uses the exact exception key in the official after-resolution stability
rule. The exception is local to the annotated entity. Similar keys, other
annotation namespaces, and annotations on neighboring entities do not
suppress the finding. An opt-in description binding remains independently
exempt. The annotation is retained in the canonical registry and published
package; it does not change the entity's attributes or its stability.

For this recipe, pass an explicit CUE policy file containing:

```cue
package registry
packagePolicy: signal_binding_stability: true
```

Use the existing --v2 --cue-file MODEL.cue --cue-policy-file POLICY.cue
check or package path. This slice covers local base entities and their
resolved bindings, not arbitrary Rego or automatic policy discovery.
Ordinary policy defaults are unchanged.

The exception cannot waive entity shape validation. Listing the same
attribute in both identity and description is invalid even on an exempted
entity. Repeated exception strings are kept in the authored order in the
package; evaluation checks membership, not the number of occurrences.
