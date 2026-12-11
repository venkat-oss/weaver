// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

// Keep source declarations in lists until their identities have been checked.
// CUE unifies identical values at a field, but Weaver rejects duplicate source
// definitions even when their values agree.
#SourceAttribute: {
	#AttributeFields
	deprecated?: #V2Deprecation
	key:         string & !=""
	// Stock accepts this exact V2 authored alias; keep raw source spelling.
	stability: #V2SignalStability | "experimental"
}
#SourceAttributeGroupHeader: {
	id: string & !=""
	// These are trusted adapter overlays, not V2 source fields.
	legacy_clear_binding_notes?: error("authored V2 attribute groups reject legacy_clear_binding_notes")
	retain_legacy_catalog?:      error("authored V2 attribute groups reject retain_legacy_catalog")
}
#SourceAttributeGroup: {
	#SourceAttributeGroupHeader
	#AttributeGroupEntries
	visibility!: "internal"
} | {
	#SourceAttributeGroupHeader
	#PublicAttributeGroupFields
	visibility!: "public"
}
#SourceMetric: {
	annotations?: #MetricPolicyAnnotations
	deprecated?:  #V2Deprecation
	#HasAssociations
	name:               string & !=""
	instrument:         #Instrument
	unit:               string & !=""
	stability:          #V2SignalStability
	brief:              string & !=""
	note?:              string
	requirement_level?: #SignalRequirement
	attributes: *[] | #GroupEntries
}

#SourceSpanAttribute: {
	annotations?:       #AttributeUseAnnotations
	ref:                string & !=""
	requirement_level:  *"recommended" | #Requirement
	note?:              string
	examples?:          #Examples
	sampling_relevant?: bool
}
#SourceSpan: {
	deprecated?:  #V2Deprecation
	annotations?: #SpanPolicyAnnotations
	#HasAssociations
	type:               string & !=""
	kind:               #SpanKind
	name:               #SpanName
	stability:          #V2SignalStability
	brief:              string & !=""
	note?:              string
	requirement_level?: #SignalRequirement
	attributes: *[] | [...#SourceSpanAttribute]
	links?: [...#SpanLink]
}

#SourceEvent: {
	deprecated?:  #V2Deprecation
	annotations?: #EventAnnotations
	#HasAssociations
	name:               string & !=""
	stability:          #EventStability
	brief:              string & !=""
	note?:              string
	requirement_level?: #SignalRequirement
	attributes: *[] | [...{
		annotations?:      #AttributeUseAnnotations
		ref:               string & !=""
		requirement_level: *"recommended" | #Requirement
		brief?:            string & !=""
		note?:             string
		examples?:         #Examples
	}]
}

#SourceEntity: {
	annotations?:       #EntityPolicyAnnotations
	deprecated?:        #V2Deprecation
	type:               string & !=""
	stability:          "stable" | "development"
	brief:              string & !=""
	note?:              string
	requirement_level?: #SignalRequirement
	// Stock accepts the obsolete requirement field but excludes it from wire:
	// identity bindings are always required regardless of the authored value.
	#IdentityRef: {ref: string & !="", requirement_level?: #Requirement}
	identity: [#IdentityRef, ...#IdentityRef]
	description: *[] | [...{
		annotations?:      #AttributeUseAnnotations
		ref:               string & !=""
		requirement_level: *"recommended" | #Requirement
		note?:             string
		examples?:         #Examples
	}]
}

#SourceMetricRefinement: {
	#MetricRefinement
	id: string & !=""
}

#SourceSpanRefinement: {
	#V2SpanRefinement
	id: string & !=""
}

#SourceEventRefinement: {
	#EventRefinement
	id: string & !=""
}

#SourceEntityRefinement: {
	#EntityRefinement
	id: string & !=""
}
#V2Source: {
	file_format: "definition/2"
	attributes: *[] | [...#SourceAttribute]
	attribute_groups: *[] | [...#SourceAttributeGroup]
	metrics: *[] | [...#SourceMetric]
	spans: *[] | [...#SourceSpan]
	events: *[] | [...#SourceEvent]
	entities: *[] | [...#SourceEntity]
	metric_refinements: *[] | [...#SourceMetricRefinement]
	event_refinements: *[] | [...#SourceEventRefinement]
	span_refinements: *[] | [...#SourceSpanRefinement]
	entity_refinements: *[] | [...#SourceEntityRefinement]
}
source: #V2Source

_attributeKeys: [for a in source.attributes {a.key}] & list.UniqueItems()
_metricNames: [for m in source.metrics {m.name}] & list.UniqueItems()
_groupIDs: [for group in source.attribute_groups {group.id}] & list.UniqueItems()
_refKeys: {
	for i, m in source.metrics {
		("\(i)"): [for entry in m.attributes for field, key in entry if field == "ref" {key}] & list.UniqueItems()
	}
}
#NeedsGroupEntries: {
	input: #GroupEntries
	value: len([for entry in input
		if entry.ref_group != _|_ || entry.brief != _|_ || entry.requirement_level == _|_ {true}]) > 0
}
_sourceMetricRefinementIDs: [for r in source.metric_refinements {r.id}] & list.UniqueItems()
_sourceEntityRefinementIDs: [for r in source.entity_refinements {r.id}] & list.UniqueItems()
_spanRefinementIDs: [for r in source.span_refinements {r.id}] & list.UniqueItems()

_spanTypes: [for span in source.spans {span.type}] & list.UniqueItems()
_spanRefs: {
	for i, span in source.spans {
		("\(i)"): [for a in span.attributes {a.ref}] & list.UniqueItems()
	}
}

_eventNames: [for event in source.events {event.name}] & list.UniqueItems()
_eventRefs: {
	for i, event in source.events {
		("\(i)"): [for a in event.attributes {a.ref}] & list.UniqueItems()
	}
}

_entityTypes: [for e in source.entities {e.type}] & list.UniqueItems()
_entityDescriptionRefs: {
	for i, e in source.entities {
		("\(i)"): [for a in e.description {a.ref}] & list.UniqueItems()
	}
}
_eventRefinementIDs: [for r in source.event_refinements {r.id}] & list.UniqueItems()

registry: {
	attributes: {
		for i, k in _attributeKeys {
			let a = source.attributes[i]
			(k): {
				type: a.type
				if a.stability == "experimental" {stability: "development"}
				if a.stability != "experimental" {stability: a.stability}
				brief: a.brief
				if a.note != _|_ {note: a.note}
				if a.examples != _|_ {examples: a.examples}
				for k, v in a if k == "deprecated" || k == "annotations" {(k): v}
			}
		}
	}
	attribute_groups: {
		for i, groupID in _groupIDs {
			(groupID): {for key, value in source.attribute_groups[i] if key != "id" {(key): value}}
		}
	}
	metrics: {
		for i, n in _metricNames {
			let m = source.metrics[i]
			(n): {
				instrument: m.instrument
				unit:       m.unit
				stability:  m.stability
				brief:      m.brief
				if m.requirement_level != _|_ {requirement_level: m.requirement_level}
				if m.note != _|_ {note: m.note}
				for k, v in m if k == "deprecated" {(k): v}
				for k, refs in m if k == "entity_associations" {(k): refs}
				for key, value in m if key == "annotations" {(key): value}
				let ordered = (#NeedsGroupEntries & {input: m.attributes}).value
				if ordered {attribute_entries: m.attributes}
				if !ordered {
					attributes: {
						for j, key in _refKeys["\(i)"] {
							(key): {for field, val in m.attributes[j] if field != "ref" {(field): val}}
						}
					}
				}
			}
		}
	}
	spans: {
		for i, spanType in _spanTypes {
			let span = source.spans[i]
			(spanType): {
				for k, v in span if k != "type" && k != "attributes" {(k): v}
				attributes: {
					for j, key in _spanRefs["\(i)"] {
						(key): {for k, v in span.attributes[j] if k != "ref" {(k): v}}
					}
				}
			}
		}
	}
	events: {
		for i, eventName in _eventNames {
			let event = source.events[i]
			(eventName): {
				for k, v in event if k != "name" && k != "attributes" {(k): v}
				attributes: {
					for j, key in _eventRefs["\(i)"] {
						(key): {for k, v in event.attributes[j] if k != "ref" {(k): v}}
					}
				}
			}
		}
	}
	entities: {
		for i, entityType in _entityTypes {
			let entity = source.entities[i]
			(entityType): {
				for k, v in entity if k != "type" && k != "identity" && k != "description" {(k): v}
				identity: [for a in entity.identity {a.ref}]
				description: {
					for j, key in _entityDescriptionRefs["\(i)"] {
						(key): {for k, v in entity.description[j] if k != "ref" {(k): v}}
					}
				}
			}
		}
	}
	metric_refinements: {
		for i, id in _sourceMetricRefinementIDs {
			(id): {for key, val in source.metric_refinements[i] if key != "id" {(key): val}}
		}
	}
	span_refinements: {
		for i, id in _spanRefinementIDs {
			(id): {for k, v in source.span_refinements[i] if k != "id" {(k): v}}
		}
	}
	entity_refinements: {
		for i, id in _sourceEntityRefinementIDs {
			(id): {for k, v in source.entity_refinements[i] if k != "id" {(k): v}}
		}
	}
	event_refinements: {
		for i, id in _eventRefinementIDs {
			(id): {for k, v in source.event_refinements[i] if k != "id" {(k): v}}
		}
	}
}

importedSignals: {
	if len(_sourceMetricRefinementIDs) > 0 {metric_refinements: resolvedRegistry.refinements.metrics}
	if len(_groupIDs) > 0 {attribute_groups: resolvedRegistry.attribute_groups}
	metrics: resolvedRegistry.metrics
	spans:   resolvedRegistry.spans
	events:  resolvedRegistry.events
	if len(_entityTypes) > 0 {entities: resolvedRegistry.entities}
	if len(_sourceEntityRefinementIDs) > 0 {entity_refinements: resolvedRegistry.refinements.entities}
	if len(_eventRefinementIDs) > 0 {
		event_refinements: {for id, ref in resolvedRegistry.refinements.events {(id): ref.resolved}}
	}
}
