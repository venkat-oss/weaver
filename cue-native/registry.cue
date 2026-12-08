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

#MetricImport: {
	schema_url:      #SchemaURL
	leaf_schema_url: #SchemaURL
	name:            string & !=""
}
#MetricImportRequest: {
	#MetricImport
	peer_schema_url?: #SchemaURL
}
#ImportedMetricAttribute: {
	#Attribute
	requirement_level: #Requirement
	provenance: {source: #SchemaURL}
}
#ImportedMetric: {
	instrument:         #Instrument
	unit:               string & !=""
	stability:          "stable" | "development"
	brief:              string & !=""
	requirement_level?: #SignalRequirement
	attributes: [string & !=""]: #ImportedMetricAttribute
}
#MetricProvider: {
	#MetricImport
	origin_schema_url?: #SchemaURL
	metric:             #ImportedMetric
}

registry: close({
	attributes: [string]: #Attribute
	metrics: {[string]: #Metric}
	spans: {[string & !=""]: #Span}
	events: {[string & !=""]: #Event}
	entities: {[string & !=""]: #Entity}
	event_refinements: {[string & !=""]: #EventRefinement}
	attribute_dependency?: #SchemaURL
	metric_import?:        #MetricImportRequest
})

// Provider facts are supplied by the local readers; this path does not
// discover remote dependencies or choose compatible versions.
dependencyInputs: close({
	attributeProvider?: close({
		schema_url: #SchemaURL
		attributes: struct.MinFields(1) & {[string & !=""]: #Attribute}
	})
	metricProvider?: #MetricProvider
	metricPeer?:     #MetricProvider
})
_providerInputs: [for k, provider in dependencyInputs if k == "attributeProvider" {provider}]
_metricProviderInputs: [
	for k, provider in dependencyInputs
	if k == "metricProvider" || k == "metricPeer" {provider},
]
_expectedMetricImports: [for k, pin in registry if k == "metric_import" {pin}]
_expectedMetricProviders: list.Concat([
	for pin in _expectedMetricImports {
		[
			{schema_url: pin.schema_url, leaf_schema_url: pin.leaf_schema_url, name: pin.name},
			for k, peer in pin if k == "peer_schema_url" {
				{schema_url: peer, leaf_schema_url: pin.leaf_schema_url, name: pin.name}
			},
		]
	},
])
_observedMetricImports: [
	for provider in _metricProviderInputs {
		{schema_url: provider.schema_url, leaf_schema_url: provider.leaf_schema_url, name: provider.name}
	},
]
_expectedProviderURLs: [for pin in _expectedMetricProviders {pin.schema_url}] & list.UniqueItems()
_observedProviderURLs: [for pin in _observedMetricImports {pin.schema_url}] & list.UniqueItems()
_importPinMatches: true &
	(list.SortStrings(_expectedProviderURLs) == list.SortStrings(_observedProviderURLs)) &
	(len([for pin in _expectedMetricProviders if list.Contains(_observedMetricImports, pin) {1}]) == len(_expectedMetricProviders))
_dependencyMode: false & (len(_providerInputs) > 0 && len(_metricProviderInputs) > 0)
_importChecks: [
	for provider in _metricProviderInputs {
		{
			uniqueProvider: true & (provider.schema_url != provider.leaf_schema_url)
			uniqueName: false & list.Contains([for name, _ in registry.metrics {name}], provider.name)
			for k, url in provider if k == "origin_schema_url" {
				originIsInBranch: true & list.Contains([provider.schema_url, provider.leaf_schema_url], url)
			}
			useOrigins: [
				for _, attribute in provider.metric.attributes {
					true & list.Contains([provider.schema_url, provider.leaf_schema_url], attribute.provenance.source)
				},
			]
		}
	},
]
_directDependencyURLs: list.Concat([_providerURLs, _expectedProviderURLs])
_dependencyURLSet: {
	for url in _directDependencyURLs {(url): true}
	for provider in _metricProviderInputs {(provider.leaf_schema_url): true}
}
_dependencyURLs: list.SortStrings([for url, _ in _dependencyURLSet {url}])

_metricCandidates: [
	for provider in _metricProviderInputs {
		{
			name:   provider.name
			origin: *provider.schema_url | #SchemaURL
			for k, url in provider if k == "origin_schema_url" {origin: url}
			metric: provider.metric
		}
	},
]
// The root requests one exact metric. Delivery via two branches does not
// create a second logical signal. A rival owner or disagreeing same-origin
// payload fails instead of picking whichever companion was supplied first.
_importedMetrics: [for i, candidate in _metricCandidates if i == 0 {candidate}]
_metricOwnersAgree: {
	for candidate in _metricCandidates {
		(candidate.name): true & (candidate.origin == _importedMetrics[0].origin)
	}
}
_metricPayloadsAgree: {
	for candidate in _metricCandidates {
		(candidate.name): true & (candidate.metric == _importedMetrics[0].metric)
	}
}

_metricSourceRequirements: {
	for name, metric in registry.metrics {
		(name): {for k, v in metric if k == "requirement_level" {(k): v}}
	}
	for provider in _importedMetrics {
		(provider.name): {for k, v in provider.metric if k == "requirement_level" {(k): v}}
	}
}
_expectedProviders: [for k, url in registry if k == "attribute_dependency" {url}]
_providerURLs: [for provider in _providerInputs {provider.schema_url}]
_providerMatches: true & (_expectedProviders == _providerURLs)

_requiredSignals: [string, ...string] & list.Concat([
	[for id, _ in registry.entities {id}],
	[for id, _ in registry.metrics {id}],
	[for id, _ in registry.events {id}],
	[for id, _ in registry.spans {id}],
	[for pin in _expectedMetricImports {pin.name}],
])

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
	for provider in _importedMetrics {
		(provider.name): {
			name: provider.name
			provenance: source: provider.origin
			requirement_level: *"recommended" | #SignalRequirement
			provider.metric
		}
	}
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
