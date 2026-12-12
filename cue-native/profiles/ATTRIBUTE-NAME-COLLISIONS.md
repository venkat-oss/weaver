# Local V2 attribute-name collisions

`attribute-name-collisions.cue` is an explicit typed CUE policy configuration
for the two rules in upstream `attribute_name_collisions.rego`. It checks
dot-boundary namespaces and colliding generated constant names. Deprecated
attributes are excluded from namespace checks, not from constant checks.
`annotations.code_generation.exclude: true` suppresses constant checks
only. No stock policies run implicitly in this isolated CUE workflow.

Use a standalone canonical CUE model for a local V2 registry and an empty,
explicit Weaver configuration:

```sh
CUE_REGISTRY=none weaver --quiet --config ./empty.toml registry check --v2 \
  --cue-file ./registry.cue \
  --cue-policy-file ./cue-native/profiles/attribute-name-collisions.cue \
  --diagnostic-format json
```

The profile rejects dependencies, selectors, other enabled rules, rule
overrides, and exclusions. Do not pass baseline inputs or finding filters;
these are outside the qualified recipe. Do not use this file as a replacement
for ordinary registry check or an arbitrary Rego policy. The checked-in
fixture and verifier compare reported finding fields and exit behavior to
a pinned stock binary; neither arm writes an artifact.
