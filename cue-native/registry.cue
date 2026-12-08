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
#SchemaURL:         string & =~"^https?://[^/?#[:space:]]+/([^/?#[:space:]]+/)*[0-9]+\\.[0-9]+\\.[0-9]+$"

// Local association expressions preserve branch order and never bind through
// dependency fallbacks. Resolved leaves have a type rather than a bare name.
#Association: (string & !="") | {one_of: [#Association, ...#Association]} | {all_of: [#Association, ...#Association]}
#Associations: [...#Association]

_declaredEntityTypes: [for entityType, _ in registry.entities {entityType}]
#ResolveAssociation: {
	input: #Association
	value: {
		if (input & string) != _|_ {
			type:    input & string
			_exists: true & list.Contains(_declaredEntityTypes, type)
		}
		if (input & {...}) != _|_ {
			for op, items in (input & {...}) {
				(op): [for child in items {(#ResolveAssociation & {input: child}).value}]
			}
		}
	}
}

#HasAssociations: {
	entity_associations?: #Associations
}

#ResolveAssociations: {
	input: #Associations
	value: [for assoc in input {(#ResolveAssociation & {input: assoc}).value}]
}

#Metric: {
	#HasAssociations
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
	#HasAssociations
	kind: #SpanKind
	name: {note: string & !=""}
	stability:          "stable" | "development"
	brief:              string & !=""
	note?:              string
	requirement_level?: #SignalRequirement
	attributes: [string]: #SpanReference
}

#Event: {
	#HasAssociations
	stability:          "stable" | "development"
	brief:              string & !=""
	note?:              string
	requirement_level?: #SignalRequirement
	attributes: [string]: #Reference
}

#Entity: {
	stability:          "stable" | "development"
	brief:              string & !=""
	note?:              string
	requirement_level?: #SignalRequirement
	identity: [string & !="", ...string & !=""] & list.UniqueItems()
	description: [string]: #Reference
}

#EventRefinement: {
	ref:                  string & !=""
	brief?:               string & !=""
	entity_associations?: #Associations
}

registry: {entities: struct.MinFields(1)} | {metrics: struct.MinFields(1)} | {spans: struct.MinFields(1)} | {events: struct.MinFields(1)}
registry: close({
	attributes: [string]: #Attribute
	metrics: {[string]: #Metric}
	spans: {[string & !=""]: #Span}
	events: {[string & !=""]: #Event}
	entities: {[string & !=""]: #Entity}
	event_refinements: {[string & !=""]: #EventRefinement}
	attribute_dependency?: #SchemaURL
})

// A single explicit, exact provider pin. Provider facts are supplied by the
// local package reader; this path does not discover or upgrade dependencies.
dependencyInputs: close({
	attributeProvider?: close({
		schema_url: #SchemaURL
		attributes: struct.MinFields(1) & {[string & !=""]: #Attribute}
	})
})
_providerInputs: [for _, provider in dependencyInputs {provider}]
_expectedProviders: [for k, url in registry if k == "attribute_dependency" {url}]
_providerURLs: [for provider in _providerInputs {provider.schema_url}]
_providerMatches: true & (_expectedProviders == _providerURLs)

_localAttributeKeys: [for key, _ in registry.attributes {key}]
_providerAttributes: {
	for provider in _providerInputs for key, value in provider.attributes {
		(key): value
	}
}
_providerNoShadowing: {
	for key, _ in _providerAttributes {(key): false & list.Contains(_localAttributeKeys, key)}
}
_effectiveAttributes: {
	registry.attributes
	_providerAttributes
}
_attributeOrigins: {
	for provider in _providerInputs for key, _ in provider.attributes {
		(key): provider.schema_url
	}
}

// Check actual declarations; a pattern alone can provide an incomplete
// attribute when evaluating an index into a closed registry.
_declaredAttributeKeys: [for key, _ in _effectiveAttributes {key}]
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

_entityAttributeRefs: {
	for entityType, entity in registry.entities {
		(entityType): {
			identity: {
				for key in entity.identity {(key): true & list.Contains(_localAttributeKeys, key)}
			}
			description: {
				for key, _ in entity.description {(key): true & list.Contains(_declaredAttributeKeys, key)}
			}
		}
	}
}
_eventRefinementRefs: {
	let names = [for name, _ in registry.events {name}]
	for id, ref in registry.event_refinements {
		(id): {
			parent:   true & list.Contains(names, ref.ref)
			distinct: true & !list.Contains(names, id)
		}
	}
}

#ResolveAttribute: {
	base: #Attribute
	key:  string
	ref:  #Reference
	value: {
		type:      base.type
		stability: base.stability
		brief:     base.brief
		if list.Contains([for name, _ in _attributeOrigins {name}], key) {
			provenance: source: _attributeOrigins[key]
		}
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
			for k, refs in metric if k == "entity_associations" {
				entity_associations: (#ResolveAssociations & {input: refs}).value
			}
			if metric.requirement_level != _|_ {
				requirement_level: metric.requirement_level
			}
			if metric.requirement_level == _|_ {
				requirement_level: "recommended"
			}
			attributes: {
				for attributeKey, use in metric.attributes {
					(attributeKey): (#ResolveAttribute & {base: _effectiveAttributes[attributeKey], key: attributeKey, ref: use}).value
				}
			}
		}
	}
}

spanOutput: {
	for spanType, span in registry.spans {
		(spanType): {
			type: spanType
			for k, v in span if !list.Contains(["attributes", "requirement_level", "entity_associations"], k) {(k): v}
			requirement_level: *"recommended" | #SignalRequirement
			for k, v in span if k == "requirement_level" {(k): v}
			for k, refs in span if k == "entity_associations" {
				entity_associations: (#ResolveAssociations & {input: refs}).value
			}
			attributes: {
				for attributeKey, use in span.attributes {
					(attributeKey): {
						(#ResolveAttribute & {
							base: _effectiveAttributes[attributeKey]
							key:  attributeKey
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
			for k, v in event if !list.Contains(["attributes", "requirement_level", "entity_associations"], k) {(k): v}
			requirement_level: *"recommended" | #SignalRequirement
			for k, v in event if k == "requirement_level" {(k): v}
			for k, refs in event if k == "entity_associations" {
				entity_associations: (#ResolveAssociations & {input: refs}).value
			}
			attributes: {
				for attributeKey, use in event.attributes {
					(attributeKey): (#ResolveAttribute & {base: _effectiveAttributes[attributeKey], key: attributeKey, ref: use}).value
				}
			}
		}
	}
}

entityOutput: {
	for entityType, entity in registry.entities {
		(entityType): {
			type: entityType
			for k, v in entity if !list.Contains(["identity", "description", "requirement_level"], k) {(k): v}
			requirement_level: *"recommended" | #SignalRequirement
			for k, v in entity if k == "requirement_level" {(k): v}
			identity: [for attributeKey in list.SortStrings(entity.identity) {{key: attributeKey, registry.attributes[attributeKey]}}]
			description: {
				for attributeKey, use in entity.description {
					(attributeKey): (#ResolveAttribute & {base: _effectiveAttributes[attributeKey], key: attributeKey, ref: use}).value
				}
			}
		}
	}
}

#EventRefinementProjection: {
	base: {...}
	input: #EventRefinement
	let fields = [for k, _ in input {k}]
	value: {
		for k, v in base if !list.Contains(fields, k) {(k): v}
		for k, v in input if k == "brief" {(k): v}

		// Iterate supplied fields rather than testing list length. An explicit
		// empty expression replaces the base; only omission inherits it.
		for k, refs in input if k == "entity_associations" {
			entity_associations: (#ResolveAssociations & {input: refs}).value
		}
	}
}

eventRefinementOutput: {
	for id, refinement in registry.event_refinements {
		(id): (#EventRefinementProjection & {base: eventOutput[refinement.ref], input: refinement}).value
	}
}
