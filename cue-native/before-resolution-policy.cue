// SPDX-License-Identifier: Apache-2.0

package registry

// Reuse the source contract without traversing the canonical registry.
// Missing requirement_level is observable here, unlike in resolved data.
_beforeResolutionDocuments: _beforeResolutionRawDocuments & [#V2Source]
_beforeResolutionConfig: #BeforeResolutionPolicy
beforeResolutionReport: {
	phase: "before_resolution"
	findings: [for metricIndex, definition in _beforeResolutionDocuments[0].metrics
		if _beforeResolutionConfig.explicit_metric_attribute_requirements[definition.name] != _|_
		for attrIndex, attr in definition.attributes
		if attr.ref != _|_ && attr.requirement_level == _|_ {
			id:        "missing_explicit_metric_attribute_requirement"
			metric:    definition.name
			attribute: attr.ref
			path: ["metrics", metricIndex, "attributes", attrIndex]
		},
	]
	passed: len(findings) == 0
}
