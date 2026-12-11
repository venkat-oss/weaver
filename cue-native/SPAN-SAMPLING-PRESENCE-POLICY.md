# Exact-owner span sampling presence policy

The optional after-resolution CUE rule `span_sampling` selects a base span
from an exact dependency owner chosen by the canonical dependency resolver.
It looks up an existing effective binding. It distinguishes omitted
`sampling_relevant` from an explicit false or true; an unbound attribute is
not an omitted sampling flag. An older owner encountered during graph
resolution does not match a promoted winner. There is no old-owner fallback
or match by provenance on the attribute catalog.

```cue
package registry
packagePolicy: rules: sampled_path: {
    select: {
        kind: "span_sampling"
        owner: "https://example.com/c/1.2.0"
        span_type: "c.moving.span"
        attribute: "c.attr2"
        state: "explicit_true" // also absent, explicit_false
    }
    diagnostic: {level: "violation", message: "Unexpected sampling use."}
}
```

Run `test-span-sampling-presence-policy.sh` with stock Weaver 0.29.0 and CUE
0.17.1. It packages the source diamond independently with pinned stock and
checks full decoded package equality with the native publisher, then passes
the actual verified CUE handoff to `vet -c` and `packageFindings`. It covers
all state/binding combinations, older owner, unknown span, unknown binding,
invalid state, and conflicting rules. The selector does not add a second
source of span data or change the package wire.

On the explicit staged-span route, provide `--cue-policy-file ./sampling.cue`
instead of `--skip-policies`. The policy must export exactly one object
named `packagePolicy`. It is evaluated independently and offline; only
concrete policy data enters the verified staged snapshot. A denial occurs
before the publisher creates the output parent or writes either file.
The exact staged metric and paired routes also accept a standalone policy.
On paired publication, metric-binding and exact-owner span sampling rules can
be combined against the same verified snapshot. Bounded base selectors still
require a skip. No stock Rego rule is claimed to implement this sampling selector.

Set `WEAVER_CLI` to the compiled candidate when qualifying the host attachment
and its allow, deny, ambiguity, and no-output behaviors end to end.
