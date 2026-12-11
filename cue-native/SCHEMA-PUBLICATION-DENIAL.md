# Explicit schema publication freeze

The existing post-resolution CUE policy may declare a violation for one or more
exact schema owners. Each rule is keyed by its machine-readable finding ID
and names the exact schema URL and a human-readable reason:

```cue
package registry

packagePolicy: rules: local_schema_release_frozen: {
	select: {kind: "schema_publication", schema_url: "https://example.test/telemetry/1.0.0"}
	diagnostic: {level: "violation", message: "This schema version is held pending rollout review."}
}
```

For a CUE registry, pass this file explicitly with `--cue-policy-file` and do
not pass `--skip-policies`. The policy reads the canonical resolved schema URL,
not an output filename or a dependency URL. An exact match emits a global
violation; a different version matches no schema rule. An absent schema rule
adds no findings to other rules, but an explicitly selected empty policy
is refused. A missing or malformed diagnostic fails validation. The policy participates in the same
post-resolution validation used by registry check and by commands that enforce
the CUE policy before writing. A nominal check success when the policy was not
provided is not proof of approval.

This is an explicit rewrite of a scoped freeze, not a loader for Rego, a
general-purpose policy interpreter, or support for skipping older authored
policies. It does not change stock-format Rego behavior or the compatibility
build. For the retirement oracle's unconditional fixture, the rewritten policy
is equivalent only on the fixture's one exact schema URL: a different owner
is a deliberate negative control.
