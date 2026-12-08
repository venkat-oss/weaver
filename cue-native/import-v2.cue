// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

// Keep source declarations in lists until their identities have been checked.
// CUE unifies identical values at a field, but Weaver rejects duplicate source
// definitions even when their values agree.
#SourceAttribute: {
	#Attribute
	key: string & !=""
}
#SourceReference: {
	#Reference
	ref: string & !=""
}
#SourceMetric: {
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

source: close({
	file_format: "definition/2"
	attributes: *[] | [...#SourceAttribute]
	metrics: *[] | [...#SourceMetric]
	spans: *[] | [...#SourceSpan]
	events: *[] | [...#SourceEvent]
})

_attributeKeys: [for a in source.attributes {a.key}] & list.UniqueItems()
_metricNames: [for m in source.metrics {m.name}] & list.UniqueItems()
_refKeys: {
	for i, m in source.metrics {
		("\(i)"): [for a in m.attributes {a.ref}] & list.UniqueItems()
	}
}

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
}

importedSignals: {metrics: output, spans: spanOutput, events: eventOutput}
