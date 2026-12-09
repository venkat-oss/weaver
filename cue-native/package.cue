// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"encoding/json"
	"encoding/yaml"
	"list"
)

// Publication records the exact versioned URLs selected from local inputs.
publication: {
	schema_url:   #SchemaURL
	stability:    "stable" | "development"
	description?: string
}

_resolvedRegistryURI: *"resolved.yaml" | (string & !="")

_dependencyIndices: {for i, url in _dependencyURLs {(url): i}}
_distinctDependency: false & list.Contains(_dependencyURLs, publication.schema_url)

_manifest: {
	file_format:           "manifest/2.0"
	schema_url:            publication.schema_url
	stability:             publication.stability
	resolved_registry_uri: _resolvedRegistryURI
	if len(_directDependencyURLs) > 0 {
		dependencies: [for url in _directDependencyURLs {{schema_url: url}}]
	}
	if publication.description != _|_ {
		description: publication.description
	}
}

#CatalogRow: {
	key:         string
	type:        string
	stability:   string
	brief:       string
	note?:       string
	examples?:   #ScalarExamples
	deprecated?: #V2Deprecation
	provenance?: {source: int & >=0}
}

_baseRows: {
	for k, v in registry.attributes {
		(k): #CatalogRow & {key: k, v}
	}
}
#SignalCatalogRows: {
	signals: {...}
	rows: {
		for id, signal in signals {
			(id): {
				for k, attr in signal.attributes {
					(k): #CatalogRow & {
						key: k
						for field, value in attr if !list.Contains(["requirement_level", "sampling_relevant", "provenance"], field) {
							(field): value
						}
						for field, value in attr if field == "provenance" {
							provenance: source: _dependencyIndices[value.source]
						}
					}
				}
			}
		}
	}

}

_useRows: (#SignalCatalogRows & {signals: output}).rows
_spanUseRows: (#SignalCatalogRows & {signals: spanOutput}).rows
_eventUseRows: (#SignalCatalogRows & {signals: eventOutput}).rows
_entityDescriptionInputs: {
	for id, entity in entityOutput {(id): attributes: entity.description}
}
_entityUseRows: (#SignalCatalogRows & {signals: _entityDescriptionInputs}).rows

// Catalog identity is independent of the CUE declaration order, including
// when the same row reaches the catalog through a use-site projection.
#CatalogKey: {
	row: #CatalogRow
	_fields: list.SortStrings([for field, _ in row {field}])
	key: json.Marshal([
		row.key,
		for field in _fields if field == "deprecated" || field == "provenance" {
			let item = row[field]
			[field, [
				for nested in list.SortStrings([for name, _ in item {name}]) {
					[nested, item[nested]]
				},
			]]
		},
		for field in _fields if field != "deprecated" && field != "provenance" {
			[field, row[field]]
		},
	])
}

// Index by complete attribute value: a use-site refinement can share the
// canonical key but require a separate catalog row.
_entries: {
	for _, a in _baseRows {((#CatalogKey & {row: a}).key): a}
	for groups in [_useRows, _spanUseRows, _eventUseRows, _entityUseRows] for _, rows in groups {
		for _, a in rows {((#CatalogKey & {row: a}).key): a}
	}
}
_catalogKeys: list.SortStrings([for k, _ in _entries {k}])
_index: {for i, k in _catalogKeys {(k): i}}
_baseKeys: list.SortStrings([for k, _ in _baseRows {k}])
_metricKeys: list.SortStrings([for k, _ in output {k}])
// Materialization carries schema URLs; protobuf/YAML catalogs index their
// own dependency list. Translate here, not when matching an entity name.
#WireAssociation: {
	input: {...}
	value: {
		for k, v in input if k == "type" {type: v}
		for k, v in input if k == "provenance" {provenance: source: _dependencyIndices[v.source]}
		for k, v in input if k == "one_of" || k == "all_of" {
			(k): [for child in v {(#WireAssociation & {input: child}).value}]
		}
	}
}
_resolvedMetrics: [
	for n in _metricKeys {
		let m = output[n]
		{
			name:       m.name
			instrument: m.instrument
			unit:       m.unit
			stability:  m.stability
			brief:      m.brief
			for k, v in m if k == "deprecated" {(k): v}

			// A missing source requirement defaults at use time but is omitted on wire.
			for field, value in _metricSourceRequirements[n] if field == "requirement_level" {
				(field): value
			}
			for k, value in m if k == "provenance" {
				provenance: source: _dependencyIndices[value.source]
			}
			for k, refs in m if k == "entity_associations" && len(refs) > 0 {
				entity_associations: [for ref in refs {(#WireAssociation & {input: ref}).value}]
			}
			let keys = list.SortStrings([for k, _ in m.attributes {k}])
			if len(keys) > 0 {
				attributes: [
					for k in keys {
						{
							base:              _index[(#CatalogKey & {row: _useRows[n][k]}).key]
							requirement_level: m.attributes[k].requirement_level
						}
					},
				]
			}
		}
	},
]

_spanKeys: list.SortStrings([for k, _ in spanOutput {k}])
_resolvedSpans: [
	for n in _spanKeys {
		let span = spanOutput[n]
		{
			for k, v in span if k != "attributes" && k != "requirement_level" && k != "entity_associations" {(k): v}
			for k, v in registry.spans[n] if k == "requirement_level" {(k): v}
			for k, refs in span if k == "entity_associations" && len(refs) > 0 {(k): refs}
			let keys = list.SortStrings([for k, _ in span.attributes {k}])
			if len(keys) > 0 {
				attributes: [
					for key in keys {
						{
							base: _index[(#CatalogKey & {row: _spanUseRows[n][key]}).key]
							for k, v in span.attributes[key] if k == "requirement_level" || k == "sampling_relevant" {(k): v}
						}
					},
				]
			}
		}
	},
]

_spanWireByName: {for span in _resolvedSpans {(span.type): span}}
_spanRefinementWire: {
	for span in _resolvedSpans {(span.type): span & {id: span.type}}
	for refinementID, refinement in normalizedSpanRefinements {
		(refinementID): {
			id: refinementID
			for field, value in _spanWireByName[refinement.parent] if field != "annotations" {(field): value}
			if len(refinement.annotations) > 0 {annotations: refinement.annotations}
		}
	}
}

_eventKeys: list.SortStrings([for k, _ in eventOutput {k}])
_resolvedEvents: [
	for n in _eventKeys {
		let event = eventOutput[n]
		{
			for k, v in event if k != "attributes" && k != "requirement_level" && k != "entity_associations" {(k): v}
			for k, v in registry.events[n] if k == "requirement_level" {(k): v}
			for k, refs in event if k == "entity_associations" && len(refs) > 0 {(k): refs}
			let keys = list.SortStrings([for k, _ in event.attributes {k}])
			if len(keys) > 0 {
				attributes: [
					for key in keys {
						{
							base:              _index[(#CatalogKey & {row: _eventUseRows[n][key]}).key]
							requirement_level: event.attributes[key].requirement_level
						}
					},
				]
			}
		}
	},
]

_eventWireByName: {for e in _resolvedEvents {(e.name): e}}
_eventRefinementWire: {
	for e in _resolvedEvents {(e.name): e & {id: e.name}}
	for refinementID, ref in registry.event_refinements {
		let parent = _eventWireByName[ref.ref]
		let overrides = [for k, _ in ref {k}]
		let refined = eventRefinementOutput[refinementID]
		(refinementID): {
			id: refinementID
			for k, v in parent if !list.Contains(overrides, k) {(k): v}
			for k, v in refined if k == "brief" && list.Contains(overrides, k) {(k): v}
			for k, v in refined if k == "entity_associations" && list.Contains(overrides, k) && len(v) > 0 {(k): v}
		}
	}
}
_entityKeys: list.SortStrings([for k, _ in entityOutput {k}])
_resolvedEntities: [
	for n in _entityKeys {
		let entity = entityOutput[n]
		{
			for k, v in entity if !list.Contains(["identity", "description", "requirement_level"], k) {(k): v}
			for k, v in registry.entities[n] if k == "requirement_level" {(k): v}
			identity: [for key in list.SortStrings(registry.entities[n].identity) {_index[(#CatalogKey & {row: _baseRows[key]}).key]}]
			let keys = list.SortStrings([for k, _ in entity.description {k}])
			if len(keys) > 0 {
				description: [
					for key in keys {
						{
							base:              _index[(#CatalogKey & {row: _entityUseRows[n][key]}).key]
							requirement_level: entity.description[key].requirement_level
						}
					},
				]
			}
		}
	},
]

// Only emit an adjacency when known from supplied package facts. A direct
// attribute projection does not claim the provider's graph is known here.
dependencyGraph: {
	(publication.schema_url): _directDependencyURLs
	for provider in _effectiveMetricBranches {
		(provider.schema_url): [provider.leaf_schema_url]
		if provider.leaf_observed {(provider.leaf_schema_url): []}
	}
}

publicationArtifacts: {
	manifest: _manifest
	resolved: {
		file_format: "resolved/2.0"
		schema_url:  publication.schema_url
		if len(_dependencyURLs) > 0 {dependencies: _dependencyURLs}
		attribute_catalog: [for k in _catalogKeys {_entries[k]}]
		registry: {
			attributes: [for k in _baseKeys {_index[(#CatalogKey & {row: _baseRows[k]}).key]}]
			attribute_groups: []
			spans:    _resolvedSpans
			metrics:  _resolvedMetrics
			events:   _resolvedEvents
			entities: _resolvedEntities
		}
		refinements: {
			spans: [for id in list.SortStrings([for id, _ in _spanRefinementWire {id}]) {_spanRefinementWire[id]}]
			metrics: [for m in _resolvedMetrics {m & {id: m.name}}]
			events: [for id in list.SortStrings([for id, _ in _eventRefinementWire {id}]) {_eventRefinementWire[id]}]
			entities: [for e in _resolvedEntities {e & {id: e.type}}]
		}
	}
}

// CLI boundary: CUE serializes both artifacts from the same evaluation.
publicationWire: {
	manifest: yaml.Marshal(publicationArtifacts.manifest)
	resolved: yaml.Marshal(publicationArtifacts.resolved)
}
