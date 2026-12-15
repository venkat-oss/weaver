@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

readMode:        *"full" | "reexport"                               @tag(readmode)
requestedMetric: *"" | string                                       @tag(metric)
companionField:  "metricProvider" | "metricPeer" | "metricCatalogs" @tag(companion)

middleManifestInput: _
middleManifest: middleManifestInput & {
	file_format:           "manifest/2.0"
	schema_url:            #SchemaURL & !=leafSchemaURL
	resolved_registry_uri: "resolved.yaml"
	dependencies: [{schema_url: #SchemaURL}]
	...
}
let leafSchemaURL = middleManifest.dependencies[0].schema_url
leafManifest: {
	file_format:           "manifest/2.0"
	schema_url:            leafSchemaURL
	resolved_registry_uri: "resolved.yaml"
	dependencies: []
	...
}
middleResolved: {
	file_format: "resolved/2.0"
	schema_url:  middleManifest.schema_url
	dependencies: [leafSchemaURL]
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

middleEdgeChecks: {
	manifestDependencyDeclared: 1 & len([for k, _ in middleManifestInput if k == "dependencies" {k}])
	resolvedURL: leafSchemaURL & middleResolved.dependencies[0]
}
#WireEntityAssociation: {type: string & !="", provenance?: {source: int & >=0}} |
	{one_of: [#WireEntityAssociation, ...#WireEntityAssociation]} |
	{all_of: [#WireEntityAssociation, ...#WireEntityAssociation]}
#OwnedEntity: {
	type: string & !=""
	identity: [int & >=0, ...(int & >=0)] & list.UniqueItems()
	description?: [...{base: int & >=0, requirement_level: #Requirement}]
	stability:          "stable" | "development"
	brief:              string & !=""
	note?:              string
	requirement_level?: #SignalRequirement
	provenance?: {source: int & >=0}
}

// Full mode demands a definition authored by the exact owner. Offline mode
// accepts only a re-export that names the exact same dependency index.
#ReadEntityIdentity: {
	entityType: string
	registryData: {attributes: [...(int & >=0)], entities: [...{type: string, ...}], ...}
	catalog: [...{key: string, ...}]
	reexportIndex: *-1 | (int & >=0)
	let allowed = ["type", "identity", "description", "stability", "brief", "note", "requirement_level"]
	let candidates = [
		for e in registryData.entities if e.type == entityType
		if len([for k, _ in e if !list.Contains(allowed, k) && k != "provenance" {k}]) == 0
		if reexportIndex == -1 && e.provenance == _|_ || reexportIndex >= 0 && list.Contains([for field, p in e if field == "provenance" {p.source}], reexportIndex) {e},
	]
	check: 1 & len(candidates)
	value: [
		for idx in (candidates & [#OwnedEntity])[0].identity {
			let row = catalog[idx] & #ProviderRow
			if reexportIndex == -1 {
				row & {if !list.Contains(registryData.attributes, idx) || row.provenance != _|_ {key: _|_}}
			}
			if reexportIndex >= 0 {
				let exact = row & {provenance: {source: reexportIndex}}
				{for k, v in exact if k != "provenance" {(k): v}}
			}
		},
	]
}
#ReadAssociation: {
	input: #WireEntityAssociation
	// Each leaf is resolved against the actual owning package. The middle
	// catalog uses its own dependency index, never the root's future index.
	let bound = [
		for k, name in input if k == "type" {
			// An unqualified wire ref in the middle is already bound to the
			// entity published by that registry. If that entity is a re-export,
			// recover its original URL before leaving the middle package.
			let indicated = [for field, p in input if field == "provenance" {p.source}]
			let localExports = [
				for field, items in middleResolved.registry if field == "entities"
				for entity in items if entity.type == name {entity},
			]
			let inferred = [
				for entity in localExports for field, p in entity if field == "provenance" {p.source},
			]
			let dependencyIndex = [
				for idx in indicated {idx},
				if len(indicated) == 0 for idx in inferred {idx},
			]
			{
				entityType: name
				if len(dependencyIndex) == 0 {
					source:        middleManifest.schema_url
					reexportIndex: -1
					registryData:  middleResolved.registry
					catalog:       middleResolved.attribute_catalog
				}
				if len(dependencyIndex) > 0 {
					originIndex: dependencyIndex[0] & 0
					singleIndex: 1 & len(dependencyIndex)
					source:      middleResolved.dependencies[originIndex]
					if readMode == "full" {
						reexportIndex: -1
						registryData:  leafResolved.registry
						catalog:       leafResolved.attribute_catalog
					}
					if readMode == "reexport" {
						reexportIndex: originIndex
						registryData:  middleResolved.registry
						catalog:       middleResolved.attribute_catalog
					}
				}
			}
		},
	]
	let bindings = [for entry in bound {#ReadEntityIdentity & {entityType: entry.entityType, registryData: entry.registryData, catalog: entry.catalog, reexportIndex: entry.reexportIndex}}]
	let children = {
		for k, items in input if k == "one_of" || k == "all_of" {
			(k): [for item in items {#ReadAssociation & {input: item}}]
		}
	}
	checks: list.Concat([
		[for entry in bound for field, count in entry if field == "singleIndex" {count}],
		[for binding in bindings {binding.check}],
		for _, group in children {list.Concat([for child in group {child.checks}])},
	])
	value: #BoundEntityAssociation & {
		for i, entry in bound {
			type: entry.entityType
			provenance: source: entry.source
			identity: bindings[i].value
		}
		for k, group in children {
			(k): [for child in group {child.value}]
		}
	}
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
	entity_associations?: [...#WireEntityAssociation]
}
#ProviderRow: {
	#Attribute...
	type: #ConcreteAttributeType
	key:  string & !=""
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
		if use.attribute.provenance.source == leafSchemaURL {
			let allowed = ["key", "type", "stability", "brief", "note", "examples"]
			let eligible = [
				for base in _leafRows
				if base.key == use.key && base.type == use.attribute.type
				if len([for field, _ in base if !list.Contains(allowed, field) {field}]) == 0 {base.key},
			]
			1 & len(eligible)
		},
	]

	let associations = list.Concat([
		for field, refs in row if field == "entity_associations" {
			[for ref in refs {#ReadAssociation & {input: ref}}]
		},
	])
	entityBindingChecks: [for association in associations {association.checks}]

	origin: _metricOwner
	payload: #ImportedMetric & {
		for k, v in row if k != "name" && k != "attributes" && k != "provenance" && k != "entity_associations" {(k): v}
		for k, _ in row if k == "entity_associations" {
			entity_associations: [for association in associations {association.value}]
		}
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
// An offline entity witness does not authorize re-exported metrics or
// leaf-owned metric attributes. Those still need their original package.
offlineScopeChecks: [
	for row in _decodedRows if readMode == "reexport" {{
		metricOwner: middleManifest.schema_url & row.origin
		attributeOwners: [for _, attr in row.payload.attributes {middleManifest.schema_url & attr.provenance.source}]
	}},
]
leafBindingChecks: [for row in _decodedRows {row.leafBindingChecks}]
entityBindingChecks: [for row in _decodedRows {row.entityBindingChecks}]
metricOriginChecks: [for row in _decodedRows {row.metricOriginChecks}]
metricProviderProjection: dependencyInputs: {
	if companionField == "metricCatalogs" {
		metricCatalogs: (middleManifest.schema_url): {
			schema_url:      middleManifest.schema_url
			leaf_schema_url: leafSchemaURL
			candidates: {
				for decoded in _decodedRows {
					(decoded.name): {origin: decoded.origin, metric: decoded.payload}
				}
			}
		}
	}
	if companionField != "metricCatalogs" {
		(companionField): {
			schema_url:      middleManifest.schema_url
			leaf_schema_url: leafSchemaURL
			if readMode == "reexport" {leaf_observed: false}
			name:              requestedMetric
			origin_schema_url: _decodedRows[0].origin
			metric:            _decodedRows[0].payload
		}
	}
}
