// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

// Keep source declarations in lists until their identities have been checked.
// CUE unifies identical values at a field, but Weaver rejects duplicate source
// definitions even when their values agree.
#SourceAttribute: {
	#LocalAttribute
	key: string & !=""
}
#SourceReference: {
	#Reference
	ref: string & !=""
}
#SourceMetric: {
	deprecated?: #V2Deprecation
	#HasAssociations
	name:               string & !=""
	instrument:         #Instrument
	unit:               string & !=""
	stability:          "stable" | "development"
	brief:              string & !=""
	requirement_level?: #SignalRequirement
	attributes: *[] | [...#SourceReference]
}

#SourceSpanAttribute: {
	ref:                string & !=""
	requirement_level:  *"recommended" | #Requirement
	note?:              string
	examples?:          #ScalarExamples
	sampling_relevant?: bool
}
#SourceSpan: {
	deprecated?:  #V2Deprecation
	annotations?: #SpanPolicyAnnotations
	#HasAssociations
	type: string & !=""
	kind: #SpanKind
	name: close({note: string & !=""})
	stability:          "stable" | "development"
	brief:              string & !=""
	note?:              string
	requirement_level?: #SignalRequirement
	attributes: *[] | [...#SourceSpanAttribute]
}

#SourceEvent: {
	deprecated?: #V2Deprecation
	#HasAssociations
	name:               string & !=""
	stability:          "stable" | "development"
	brief:              string & !=""
	note?:              string
	requirement_level?: #SignalRequirement
	attributes: *[] | [...{
		ref:               string & !=""
		requirement_level: *"recommended" | #Requirement
		note?:             string
		examples?:         #ScalarExamples
	}]
}

#SourceEntity: {
	deprecated?:        #V2Deprecation
	type:               string & !=""
	stability:          "stable" | "development"
	brief:              string & !=""
	note?:              string
	requirement_level?: #SignalRequirement
	identity: [{ref: string & !=""}, ...{ref: string & !=""}]
	description: *[] | [...{
		ref:               string & !=""
		requirement_level: *"recommended" | #Requirement
		note?:             string
		examples?:         #ScalarExamples
	}]
}

#SourceSpanRefinement: {
	#SpanRefinement
	id: string & !=""
}

#SourceEventRefinement: {
	#EventRefinement
	id: string & !=""
}

source: close({
	file_format: "definition/2"
	attributes: *[] | [...#SourceAttribute]
	metrics: *[] | [...#SourceMetric]
	spans: *[] | [...#SourceSpan]
	events: *[] | [...#SourceEvent]
	entities: *[] | [...#SourceEntity]
	event_refinements: *[] | [...#SourceEventRefinement]
	span_refinements: *[] | [...#SourceSpanRefinement]
})

_attributeKeys: [for a in source.attributes {a.key}] & list.UniqueItems()
_metricNames: [for m in source.metrics {m.name}] & list.UniqueItems()
_refKeys: {
	for i, m in source.metrics {
		("\(i)"): [for a in m.attributes {a.ref}] & list.UniqueItems()
	}
}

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
				type:      a.type
				stability: a.stability
				brief:     a.brief
				if a.note != _|_ {note: a.note}
				if a.examples != _|_ {examples: a.examples}
				for k, v in a if k == "deprecated" {(k): v}
			}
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
				for k, v in m if k == "deprecated" {(k): v}
				for k, refs in m if k == "entity_associations" {(k): refs}
				attributes: {
					for j, k in _refKeys["\(i)"] {
						let a = m.attributes[j]
						(k): {
							requirement_level: a.requirement_level
							if a.note != _|_ {note: a.note}
							if a.examples != _|_ {examples: a.examples}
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
	span_refinements: {
		for i, id in _spanRefinementIDs {
			(id): {for k, v in source.span_refinements[i] if k != "id" {(k): v}}
		}
	}
	event_refinements: {
		for i, id in _eventRefinementIDs {
			(id): {for k, v in source.event_refinements[i] if k != "id" {(k): v}}
		}
	}
}

importedSignals: {
	metrics: resolvedRegistry.metrics
	spans:   resolvedRegistry.spans
	events:  resolvedRegistry.events
	if len(_entityTypes) > 0 {entities: resolvedRegistry.entities}
	if len(_eventRefinementIDs) > 0 {
		event_refinements: {for id, ref in resolvedRegistry.refinements.events {(id): ref.resolved}}
	}
}
