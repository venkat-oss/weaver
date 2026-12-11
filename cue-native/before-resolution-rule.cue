// SPDX-License-Identifier: Apache-2.0

package registry

// The typed declaration retains authored absence, unlike the resolved model.
#CheckBeforeResolution: {
	source: #V2Source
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
	]
}
