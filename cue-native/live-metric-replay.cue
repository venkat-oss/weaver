@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

// This local replay lane projects concrete scalar metric bindings. Reject
// unsupported registry semantics before replay rather than discarding them.
_liveMetricUnsupportedBindings: [
	for metric in materialized.metrics
	for key, _ in metric
	if key == "entity_associations" {key},
]
_liveMetricUnsupportedAttributes: [
	for metric in materialized.metrics
	for attr in metric.attributes
	if (attr.type & #ScalarType) == _|_ {attr.key},
	for key, attr in resolvedRegistry.attributes.local
	if (attr.type & #ScalarType) == _|_ {key},
]
_liveMetricReplaySupported: true & (len(resolvedRegistry.dependencies.closure) == 0 &&
	len(materialized.metrics) > 0 &&
	len(materialized.spans) == 0 &&
	len(materialized.events) == 0 &&
	len(materialized.entities) == 0 &&
	len([for _, group in registry.attribute_groups {group}]) == 0 &&
	len([for _, refs in resolvedRegistry.refinements for _, ref in refs {ref}]) == 0 &&
	len(_liveMetricUnsupportedBindings) == 0 &&
	len(_liveMetricUnsupportedAttributes) == 0)

liveMetricReplayRegistry: {
	if _liveMetricReplaySupported {
		schema_url: resolvedRegistry.publication.schema_url
		attributes: [
			for attributeKey in list.SortStrings([for k, _ in resolvedRegistry.attributes.local {k}]) {
				key: attributeKey
				for field, value in resolvedRegistry.attributes.local[attributeKey] if field != "key" {(field): value}
			},
		]
		spans: []
		metrics: [
			for row in materialized.metrics {
				metric: {for k, v in row if k != "attributes" {(k): v}}
				attributes: [
					for binding in row.attributes {
						base: {for k, v in binding if k != "requirement_level" {(k): v}}
						requirement_level: binding.requirement_level
					},
				]
			},
		]
	}
}

// These maps are injected from the validated sample file, not derived from
// the registry. Spelling is checked even when a sample has no registry match.
_liveMetricReplayNames: {[string]: true}
_liveMetricReplayAttributeKeys: {[string]: true}

liveMetricReplayAdvice: {
	metrics: close({
		for name, _ in _liveMetricReplayNames {
			(name): [
				if name !~ "^[a-z][a-z0-9]*([._][a-z0-9]+)*$" {
					id:    "invalid_format"
					level: "violation"
					context: metric_name: name
					message: "Metric name '\(name)' does not match name formatting rules."
				},
			]
		}
	})
	attributes: close({
		for key, _ in _liveMetricReplayAttributeKeys {
			(key): [
				if key !~ "^[a-z][a-z0-9]*([._][a-z0-9]+)*$" {
					id:    "invalid_format"
					level: "violation"
					context: attribute_key: key
					message: "Attribute key '\(key)' does not match name formatting rules."
				},
			]
		}
	})
}

// Only metric-point occurrences use namespace-shape advice. The same key can
// bind on one metric and be unbound on another, so Rust selects between these
// CUE-computed rows using the actual signal binding from the existing matcher.
liveMetricNamespaceShapeByAttribute: close({
	for key, _ in _liveMetricReplayAttributeKeys {
		(key): {
			let rule = #LiveNamespaceShapeByKey & {attributeKey: key}
			missingNamespace:  rule.missingNamespace
			boundExtensions:   rule.boundExtensions
			unboundExtensions: rule.unboundExtensions
		}
	}
})
