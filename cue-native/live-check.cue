@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

_liveCheckUnsupportedSpanFields: [
	for _, span in resolvedRegistry.spans
	for key, _ in span
	if key == "links" || key == "entity_associations" {key},
]
_liveCheckUnsupportedTypes: [
	for key, attr in resolvedRegistry.attributes.local
	if (attr.type & #ScalarType) == _|_ {key},
]
_liveCheckLocalScalarSpansOnly: true & (len(resolvedRegistry.dependencies.closure) == 0 &&
	len(materialized.spans) > 0 &&
	len(materialized.metrics) == 0 &&
	len(materialized.events) == 0 &&
	len(materialized.entities) == 0 &&
	len([for _, g in registry.attribute_groups {g}]) == 0 &&
	len([for _, refs in resolvedRegistry.refinements for _, ref in refs {ref}]) == 0 &&
	len(_liveCheckUnsupportedSpanFields) == 0 &&
	len(_liveCheckUnsupportedTypes) == 0)

liveCheckRegistry: {
	if _liveCheckLocalScalarSpansOnly {
		schema_url: resolvedRegistry.publication.schema_url
		attributes: [
			for attributeKey in list.SortStrings([for k, _ in resolvedRegistry.attributes.local {k}]) {
				key: attributeKey
				for field, value in resolvedRegistry.attributes.local[attributeKey] if field != "key" {(field): value}
			},
		]
		spans: [
			for signal in materialized.spans {
				// Stock exposes a refinement alias for every base span.
				id: signal.type
				span: {
					for field, value in signal if field != "attributes" {(field): value}
				}
				attributes: [
					for attribute in signal.attributes {
						base: {
							for field, value in attribute
							if field != "requirement_level" && field != "sampling_relevant" {(field): value}
						}
						requirement_level: attribute.requirement_level
						if attribute.sampling_relevant != _|_ {
							sampling_relevant: attribute.sampling_relevant
						}
					},
				]
			},
		]
	}
}
