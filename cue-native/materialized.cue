@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

// The bounded signal view for policies and generators, not the publication wire schema.
// Close emitted attribute rows after extending the canonical value with its key.
materialized: {
	if len(_publicAttributeGroupIDs) > 0 {
		attribute_groups: [
			for groupID in _publicAttributeGroupIDs let group = _publicAttributeGroups[groupID] {
				for field, val in group if field != "attributes" {
					(field): val...
				}
				attributes: [
					for attrKey in _publicAttributeGroupMemberOrder[groupID] {
						close({
							key: attrKey
							group.attributes[attrKey]...
						})
					},
				]
			},
		]
	}
	metrics: [
		for metricName, m in resolvedRegistry.metrics {
			{
				name:              metricName
				instrument:        m.instrument
				unit:              m.unit
				stability:         m.stability
				brief:             m.brief
				requirement_level: m.requirement_level...
				for k, v in m if k == "entity_associations" || k == "provenance" || k == "deprecated" || k == "annotations" || k == "note" {
					(k): v...
				}
				attributes: [for attributeKey, a in m.attributes {
					close({
						key: attributeKey
						a...
					})
				}]
			}
		},
	]
	spans: [
		for _, span in resolvedRegistry.spans {
			{
				// Stock Forge models span attributes but does not expose links.
				for k, v in span if k != "attributes" && k != "links" {
					(k): v...
				}
				attributes: [for attributeKey, a in span.attributes {
					close({
						key: attributeKey
						a...
					})
				}]
			}
		},
	]
	events: [
		for _, event in resolvedRegistry.events {
			{
				for k, v in event if k != "attributes" {
					(k): v...
				}
				attributes: [for attributeKey, a in event.attributes {
					close({
						key: attributeKey
						a...
					})
				}]
			}
		},
	]
	entities: [
		for _, entity in resolvedRegistry.entities {
			{
				for k, v in entity if k != "description" {
					(k): v...
				}
				description: [for attributeKey, a in entity.description {
					close({
						key: attributeKey
						a...
					})
				}]
			}
		},
	]
	for kind, refinements in resolvedRegistry.refinements if kind == "metrics" {
		metric_refinements: [
			for refinementID in list.SortStrings([for id, _ in refinements {
				id
			}])
			let refined = refinements[refinementID].resolved {
				id: refinementID
				for key, val in refined if key != "attributes" {
					(key): val...
				}
				attributes: [
					for attrKey in list.SortStrings([for key, _ in refined.attributes {
						key
					}]) {
						close({
							key: attrKey
							refined.attributes[attrKey]...
						})
					},
				]
			},
		]
	}
	event_refinements: [
		for refinementID, refinement in resolvedRegistry.refinements.events let event = refinement.resolved {
			{
				id: refinementID
				for k, v in event if k != "attributes" {
					(k): v...
				}
				attributes: [for attributeKey, a in event.attributes {
					close({
						key: attributeKey
						a...
					})
				}]
			}
		},
	]
}
