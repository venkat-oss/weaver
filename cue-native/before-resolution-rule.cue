@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

// The typed declaration retains authored absence, unlike the resolved model.
#CheckBeforeResolution: {
	raw: {...}
	source: #V2Source & raw
	policy: #BeforeResolutionPolicy
	findings: [for metricIndex, definition in source.metrics
		if policy.explicit_metric_attribute_requirements[definition.name] != _|_
		for attrIndex, attr in definition.attributes
		if attr.ref != _|_ && attr.requirement_level == _|_ {
			id:        "missing_explicit_metric_attribute_requirement"
			metric:    definition.name
			attribute: attr.ref
			path: ["metrics", metricIndex, "attributes", attrIndex]
		},
		for spanIndex, declaration in source.spans
		if policy.explicit_span_attribute_requirements[declaration.type] != _|_
		for attrIndex, attr in declaration.attributes
		// The typed span source supplies a recommended default. Read
		// the same position in the raw list to check authored presence.
		if raw.spans[spanIndex].attributes[attrIndex].requirement_level == _|_ {
			id:        "missing_explicit_span_attribute_requirement"
			span:      declaration.type
			attribute: attr.ref
			path: ["spans", spanIndex, "attributes", attrIndex]
		},
	]
}
