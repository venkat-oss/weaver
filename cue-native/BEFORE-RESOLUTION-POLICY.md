# Opt-in native V2 authoring policy

Run `cue-native/import-v2-with-authoring-policy.sh MODEL.yaml POLICY.cue`
for an explicit policy gate before importing one local V2 definition document.
The policy file contains a concrete CUE value, for example:

```cue
package registry

beforeResolutionPolicy: {
    explicit_metric_attribute_requirements: {
        "lab.requests": true
    }
}
```

Each listed metric must explicitly author a requirement level on every direct
attribute reference. Group inclusions are not direct references. An omitted
level fails, even if resolution would supply the same value as an explicit
`recommended`. The gate deliberately does not assert that this is a stock
Weaver rule.

The adapter extracts and validates the policy without registry data in scope.
Only the selected concrete policy enters CUE evaluation with the model. It
decodes the source once and verifies its typed shape using the same V2 authoring
contract as the existing importer. A denial emits just a structured
`before_resolution` report on stderr (including source list indices) and no
resolved output. A pass gives that same decoded input to canonical validation
and prints the normal `--signals` JSON projection only if resolution succeeds.
Canonical resolution can still refuse unresolved references or duplicate
declarations.

This narrow command does not install a default policy, replace post-resolution
policy, execute or translate Rego, alter `weaver registry check`, or accept a
directory or imported dependency graph. Its scope is not a claim of stock
before-resolution parity.

For base spans, select exact authored type names with
`explicit_span_attribute_requirements: {"my.span": true}`. A policy may
select metrics, spans, or both. An omitted span binding requirement is
rejected even though both stock and canonical CUE resolve it to the same
value as authored `recommended`. Span refinements are outside this rule.

## Run the same rules in Weaver

```sh
weaver registry check -r ./model --cue-authoring-policy-file ./authoring-policy.cue
```

The flag opts into the CUE route in either build profile. Use a regular policy
file outside the flat model directory. The checker can read 1–32 V2 YAML
definitions and an optional dependency-free V2 manifest. A denial identifies
the authored file and its source-list position, without materializing the
registry. If the authored check passes, the same decoded files go through
canonical validation, then the optional `registry-policy.cue` in the model
directory. This later policy sees the resolved registry, not authored omissions.

The option does not accept legacy Rego, skipped policies, remote inputs,
baselines, or resolution/policy overrides. Ordinary checks without the flag
are unchanged. This authored phase is a new CUE capability, not a port of
stock V2 behavior; stock does not evaluate V2 before-resolution Rego rules.
