// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

requestedMetric: *"" | string                                       @tag(metric)
companionField:  "metricProvider" | "metricPeer" | "metricCatalogs" @tag(companion)

middleManifest: {
	file_format:           "manifest/2.0"
	schema_url:            #SchemaURL & !=leafManifest.schema_url
	resolved_registry_uri: "resolved.yaml"
	dependencies: [{schema_url: leafManifest.schema_url}]
	...
}
leafManifest: {
	file_format:           "manifest/2.0"
	schema_url:            #SchemaURL
	resolved_registry_uri: "resolved.yaml"
	dependencies: []
	...
}
middleResolved: {
	file_format: "resolved/2.0"
	schema_url:  middleManifest.schema_url
	dependencies: [leafManifest.schema_url]
	registry: {metrics: [...{name: string, ...}], ...}
	attribute_catalog: [...{key: string, ...}]
	...
}
leafResolved: {
	file_format: "resolved/2.0"
	schema_url:  leafManifest.schema_url
	dependencies: []
	registry: {
		attributes: [...(int & >=0)] & list.UniqueItems()
		metrics: [...{name: string, ...}]
		...
	}
	attribute_catalog: [...{key: string, ...}]
	...
}

#ProviderMetric: {
	name:               string & !=""
	instrument:         #Instrument
	unit:               string & !=""
	stability:          "stable" | "development"
	brief:              string & !=""
	requirement_level?: #SignalRequirement
	provenance?: {source: int & >=0}
	attributes: *[] | [...{base: int & >=0, requirement_level: #Requirement}]
}
#ProviderRow: {
	#Attribute
	key: string & !=""
	provenance?: {source: int & >=0}
}

#ReadMetric: {
	name: string & !=""
	row:  #ProviderMetric
	_leafRows: [for i in leafResolved.registry.attributes {leafResolved.attribute_catalog[i]}]
	_metricOriginFields: [for k, v in row if k == "provenance" {v}]
	_metricOwner: *middleManifest.schema_url | #SchemaURL
	for origin in _metricOriginFields {
		_metricOwner: middleResolved.dependencies[origin.source]
	}
	metricOriginChecks: [
		for _ in _metricOriginFields {
			// A same-named but excluded (or otherwise unsupported) leaf export
			// must not authorize the old re-export.
			let allowed = ["name", "instrument", "unit", "stability", "brief", "requirement_level", "attributes"]
			let owned = [
				for m in leafResolved.registry.metrics
				if m.name == name
				if len([for field, _ in m if !list.Contains(allowed, field) {field}]) == 0 {m.name},
			]
			1 & len(owned)
		},
	]

	_metricUses: [
		for use in row.attributes {
			let bound = middleResolved.attribute_catalog[use.base] & #ProviderRow
			{
				key: bound.key
				attribute: {
					for k, v in bound if k != "key" && k != "provenance" {(k): v}
					requirement_level: use.requirement_level
					if bound.provenance == _|_ {
						provenance: source: middleManifest.schema_url
					}
					for k, origin in bound if k == "provenance" {
						provenance: source: middleResolved.dependencies[origin.source]
					}
				}
			}
		},
	]
	_metricUseKeys: [for use in _metricUses {use.key}] & list.UniqueItems()

	// Evaluate these checks explicitly before emitting the companion. A hidden
	// validation field under a projected catalog row can be skipped by export.
	leafBindingChecks: [
		for use in _metricUses
		if use.attribute.provenance.source == leafManifest.schema_url {
			let allowed = ["key", "type", "stability", "brief", "note", "examples"]
			let eligible = [
				for base in _leafRows
				if base.key == use.key && base.type == use.attribute.type
				if len([for field, _ in base if !list.Contains(allowed, field) {field}]) == 0 {base.key},
			]
			1 & len(eligible)
		},
	]

	origin: _metricOwner
	payload: #ImportedMetric & {
		for k, v in row if k != "name" && k != "attributes" && k != "provenance" {(k): v}
		attributes: {for i, k in _metricUseKeys {(k): _metricUses[i].attribute}}
	}
}
_selectedRows: [
	for m in middleResolved.registry.metrics
	if companionField == "metricCatalogs" || m.name == requestedMetric {m}
]
if companionField != "metricCatalogs" {_selectedRows: [{name: requestedMetric, ...}]}
_selectedNames: [for m in _selectedRows {m.name}] & list.UniqueItems()
_decodedRows: [
	for i, metricName in _selectedNames {
		#ReadMetric & {name: metricName, row: _selectedRows[i]}
	},
]
leafBindingChecks: [for row in _decodedRows {row.leafBindingChecks}]
metricOriginChecks: [for row in _decodedRows {row.metricOriginChecks}]
metricProviderProjection: dependencyInputs: {
	if companionField == "metricCatalogs" {
		metricCatalogs: (middleManifest.schema_url): {
			schema_url:      middleManifest.schema_url
			leaf_schema_url: leafManifest.schema_url
			candidates: {
				for decoded in _decodedRows {
					(decoded.name): {origin: decoded.origin, metric: decoded.payload}
				}
			}
		}
	}
	if companionField != "metricCatalogs" {
		(companionField): {
			schema_url:        middleManifest.schema_url
			leaf_schema_url:   leafManifest.schema_url
			name:              requestedMetric
			origin_schema_url: _decodedRows[0].origin
			metric:            _decodedRows[0].payload
		}
	}
}
