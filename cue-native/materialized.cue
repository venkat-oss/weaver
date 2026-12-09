// SPDX-License-Identifier: Apache-2.0

package registry

// The bounded signal view for policies and generators, not the publication wire schema.
materialized: {
	metrics: [
		for metricName, m in resolvedRegistry.metrics {
			{
				name:              metricName
				instrument:        m.instrument
				unit:              m.unit
				stability:         m.stability
				brief:             m.brief
				requirement_level: m.requirement_level
				for k, v in m if k == "entity_associations" || k == "provenance" || k == "deprecated" {(k): v}
				attributes: [for attributeKey, a in m.attributes {{key: attributeKey, a}}]
			}
		},
	]
	spans: [
		for _, span in resolvedRegistry.spans {
			{
				for k, v in span if k != "attributes" {(k): v}
				attributes: [for attributeKey, a in span.attributes {{key: attributeKey, a}}]
			}
		},
	]
	events: [
		for _, event in resolvedRegistry.events {
			{
				for k, v in event if k != "attributes" {(k): v}
				attributes: [for attributeKey, a in event.attributes {{key: attributeKey, a}}]
			}
		},
	]
	entities: [
		for _, entity in resolvedRegistry.entities {
			{
				for k, v in entity if k != "description" {(k): v}
				description: [for attributeKey, a in entity.description {{key: attributeKey, a}}]
			}
		},
	]
	event_refinements: [
		for refinementID, refinement in resolvedRegistry.refinements.events let event = refinement.resolved {
			{
				id: refinementID
				for k, v in event if k != "attributes" {(k): v}
				attributes: [for attributeKey, a in event.attributes {{key: attributeKey, a}}]
			}
		},
	]
}
