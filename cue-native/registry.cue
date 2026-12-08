// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"list"
	"struct"
)

#Requirement: "required" | "recommended" | "opt_in" | {
	conditionally_required: string & !=""
}

#ScalarType:   "string" | "int" | "boolean" | "double"
#Int64:        int & >=-9223372036854775808 & <=9223372036854775807
#FiniteDouble: number & >=-1.7976931348623157e308 & <=1.7976931348623157e308
#ScalarExamples: (string | bool | number) | [...(string | bool | number)]

#ExamplesByType: {
	string: string | [...string]
	int: #Int64 | [...#Int64]
	boolean: bool | [...bool]
	double: #FiniteDouble | [...#FiniteDouble]
}

#Attribute: {
	type:      #ScalarType
	stability: "stable" | "development"
	brief:     string & !=""
	note?:     string
	examples?: #ExamplesByType[type]
}

#Reference: {
	requirement_level: #Requirement
	note?:             string
	examples?:         #ScalarExamples
}

#Instrument:        "counter" | "updowncounter" | "gauge" | "histogram"
#SignalRequirement: "recommended" | "opt_in"

#Metric: {
	instrument:         #Instrument
	unit:               string & !=""
	stability:          "stable" | "development"
	brief:              string & !=""
	requirement_level?: #SignalRequirement
	attributes: [string]: #Reference
}

#SpanKind: "internal" | "client" | "server" | "producer" | "consumer"

#SpanReference: {
	#Reference
	sampling_relevant?: bool
}

#Span: {
	kind: #SpanKind
	name: {note: string & !=""}
	stability:          "stable" | "development"
	brief:              string & !=""
	note?:              string
	requirement_level?: #SignalRequirement
	attributes: [string]: #SpanReference
}

#Event: {
	stability:          "stable" | "development"
	brief:              string & !=""
	note?:              string
	requirement_level?: #SignalRequirement
	attributes: [string]: #Reference
}

registry: {metrics: struct.MinFields(1)} | {spans: struct.MinFields(1)} | {events: struct.MinFields(1)}
registry: close({
	attributes: [string]: #Attribute
	metrics: {[string]: #Metric}
	spans: {[string & !=""]: #Span}
	events: {[string & !=""]: #Event}
})

// Check actual declarations; a pattern alone can provide an incomplete
// attribute when evaluating an index into a closed registry.
_declaredAttributeKeys: [for key, _ in registry.attributes {key}]
_declaredReferences: {
	for kind, signals in {metrics: registry.metrics, spans: registry.spans, events: registry.events} {
		(kind): {
			for id, signal in signals {
				(id): {
					for key, _ in signal.attributes {
						(key): true & list.Contains(_declaredAttributeKeys, key)
					}
				}
			}
		}
	}
}

#ResolveAttribute: {
	base: #Attribute
	ref:  #Reference
	value: {
		type:              base.type
		stability:         base.stability
		brief:             base.brief
		requirement_level: ref.requirement_level
		if ref.note != _|_ {note: ref.note}
		if ref.note == _|_ && base.note != _|_ {note: base.note}
		if ref.examples != _|_ {examples: ref.examples}
		if ref.examples == _|_ && base.examples != _|_ {examples: base.examples}
		examples?: #ExamplesByType[base.type]
	}
}

output: {
	for metricName, metric in registry.metrics {
		(metricName): {
			name:       metricName
			instrument: metric.instrument
			unit:       metric.unit
			stability:  metric.stability
			brief:      metric.brief
			if metric.requirement_level != _|_ {
				requirement_level: metric.requirement_level
			}
			if metric.requirement_level == _|_ {
				requirement_level: "recommended"
			}
			attributes: {
				for key, use in metric.attributes {
					(key): (#ResolveAttribute & {base: registry.attributes[key], ref: use}).value
				}
			}
		}
	}
}

spanOutput: {
	for spanType, span in registry.spans {
		(spanType): {
			type: spanType
			for k, v in span if k != "attributes" && k != "requirement_level" {(k): v}
			requirement_level: *"recommended" | #SignalRequirement
			for k, v in span if k == "requirement_level" {(k): v}
			attributes: {
				for key, use in span.attributes {
					(key): {
						(#ResolveAttribute & {
							base: registry.attributes[key]
							ref: {for k, v in use if k != "sampling_relevant" {(k): v}}
						}).value
						for k, v in use if k == "sampling_relevant" {(k): v}
					}
				}
			}
		}
	}
}

eventOutput: {
	for eventName, event in registry.events {
		(eventName): {
			name: eventName
			for k, v in event if k != "attributes" && k != "requirement_level" {(k): v}
			requirement_level: *"recommended" | #SignalRequirement
			for k, v in event if k == "requirement_level" {(k): v}
			attributes: {
				for key, use in event.attributes {
					(key): (#ResolveAttribute & {base: registry.attributes[key], ref: use}).value
				}
			}
		}
	}
}
