# Declarative metric binding policy

A closed rule map is an additive extension to the existing trusted
`--cue-policy-file` lane. It is not a general-purpose policy interpreter or a
translation of existing Rego. This first selector reads resolved metric bindings:

```cue
package registry

packagePolicy: rules: telemetry_identifier_not_required: {
	select: {
		kind:        "metric_binding"
		attribute:   "demo.request.id"
		requirement: "required"
	}
	diagnostic: {
		level:   "violation"
		message: "Request identifier must not be required."
	}
}
```

The rule key doubles as the diagnostic ID. Separate files in the same
trusted CUE module can add different keyed rules, or strengthen an existing
rule by constraining a field. For example, a second file can set
`packagePolicy: rules: telemetry_identifier_not_required: select: instrument: "histogram"`.
Contradictory values for the same rule ID fail whole-snapshot CUE validation.
A keyed input avoids pretending that list unification appends entries; the
projection emits a stable ordered findings list. IDs start with a lowercase
ASCII letter and may contain lowercase letters, digits, underscores, dots
or hyphens. A separate `schema_publication` selector can be composed in the
same map under another rule ID; its finding has no metric context.

The selector matches an exact attribute key and effective plain `required`
or `recommended` requirement, and optionally the metric's instrument. Missing
attributes and nonmatching requirements are not findings. More complex
requirement shapes are not coerced to strings. Metric name, signal type and
attribute context come from the canonical match; callers cannot supply
arbitrary code or a finding context through this shape. Only violation
severity is in scope. Existing custom Rego, legacy finding filters, other
signal kinds, template assertions, and runtime/advice policy remain separate
capabilities.

The proof reuses the authored binding-dependent stock fixture in
`test-package-policy.sh`. Run `test-declarative-metric-binding-policy.sh`
against pinned Weaver and CUE to compare complete semantic findings, verify
composed and conflicting fragments, and exercise nonmatching controls.
Supply `WEAVER_CLI` for the actual pre-write no-effect check against an
occupied destination; a standalone CUE export does not qualify the CLI path.
