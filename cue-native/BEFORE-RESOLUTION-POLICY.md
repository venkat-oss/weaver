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
