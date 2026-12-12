# Scope a metric-binding policy to one metric

An explicit CUE package policy with a metric_binding selector can include
metric_name to match one canonical resolved metric name exactly. Omit it
to retain the existing all-metrics selector. It is not a glob or substring;
attribute name, effective requirement level, and optional instrument must
also match. The selector only controls findings. It does not rewrite
the model, change bindings, or remove a metric.

```cue
package registry
packagePolicy: rules: request_identifier_required: {
	select: {
		kind: "metric_binding"
		metric_name: "demo.frontend.duration"
		attribute: "demo.request.id"
		requirement: "required"
		instrument: "histogram"
	}
	diagnostic: {
		level: "violation"
		message: "Request identifier must not be required."
	}
}
```

Pass this policy explicitly via --cue-policy-file with a canonical CUE
model and --v2. Normal registry checks and default policy selection are
unchanged. The isolated oracle compares exact report objects with a
stock authored rule and verifies publication stays blocked by findings.
