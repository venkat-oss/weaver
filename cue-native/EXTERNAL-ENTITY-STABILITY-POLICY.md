# Owner-bound external entity stability

The association provider reader can retain the stability observed in one
independent published artifact. `external_entities[owner][type]` keeps the
entity's required identity and optional typed `stability_evidence`. The
evidence carries the provider schema URL and is separate from the identity
attribute's stability. The reader checks the manifest and resolved wire agree
on owner, rejects dependencies in this provider lane, and does not infer missing
entity stability. Imported identity-only facts still work for existing
association consumers; they are insufficient for a stability decision.

For a trusted CUE registry with this provider, explicitly select one owner:

```cue
package registry
packagePolicy: rules: unstable_entity_association: {
	select: {kind: "stable_metric_external_entity", owner: "https://example.com/entities-dep/1.0.0"}
	diagnostic: {level: "violation", message: "Stable signal"}
}
```

This predicate checks stable local base metrics whose bound entity leaves have
that exact external owner. Its diagnostic message adds the canonical metric
name, entity type and observed stability to the author-provided lead text.
Unknown or non-direct owners and missing evidence for a selected leaf fail
validation. There is no fallback to a same-named local entity, another owner,
a default value or the identity attribute. Additional appearances of the
same selected entity within one metric are one target, not additional IDs.

The pinned stock oracle covers the repository's pristine external-provider
`all_of` fixture: development `host` denies, stable `service` does not.
This is not default policy, a Rego interpreter, a general stability assertion
for local or imported signals, or parity for refinements, compound trees or
transitive/re-exported entity providers. No new published wire field or reverse
wire reconstruction is asserted. Configure and load the observed provider
separately; the selector itself does not fetch anything.
