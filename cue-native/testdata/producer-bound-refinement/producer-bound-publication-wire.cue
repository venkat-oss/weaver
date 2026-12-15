@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

// Pure, test-only stock wire projection from the checked deep snapshot.
// No output path, unverified seed, package writer, or routing.
package registry

import (
	"encoding/json"
	"encoding/yaml"
	"list"
)

let pinnedReport = producerBoundRefinementReport & {
	scope: "pinned-local-fixture-report"
	proof: publication_admitted: false
}

let deepWireSnapshot = json.Unmarshal(json.Marshal(pinnedReport.proof))
let deepWireDependencies = deepWireSnapshot.closure
let deepWireDependencyIndex = {for i, owner in deepWireDependencies {(owner): i}}

// The verified projection contains no base signals or publicly declared
// attributes. Catalog rows are the exact resolved binding occurrences.
// Use package.cue's shared complete-row identity, not key+owner alone.
#DeepWireCatalogRow: {
	#CatalogRow...
	key:   string & !=""
	type:  "int" | "string"
	brief: string & !=""
	note?: string
	examples: [...(int | string)]
	stability: "stable"
	provenance: source: int & >=0
	annotations?: _|_
	deprecated?:  _|_
}

let deepWirePhysicalRows = {
	for row in deepWireSnapshot.metric_refinements {
		(row.id): {
			for key in row.binding_order {
				let binding = row.metric.attributes[key]
				let srcOwner = binding.provenance.source
				let attributeKey = key
				(key): #DeepWireCatalogRow & {
					key: attributeKey
					for field, value in binding if field != "requirement_level" && field != "provenance" {
						(field): value
					}
					provenance: source: deepWireDependencyIndex[srcOwner]
				}
			}
		}
	}
}
let deepWireRowsByIdentity = {
	for _, physicalRows in deepWirePhysicalRows
	for _, row in physicalRows {
		let physical = row
		let identity = (#CatalogKey & {row: physical}).key
		(identity): physical
	}
}
let deepWireIdentities = list.SortStrings([for identity, _ in deepWireRowsByIdentity {identity}])
let deepWireIndex = {for i, identity in deepWireIdentities {(identity): i}}

let deepWireRefinementMap = {
	for row in deepWireSnapshot.metric_refinements {
		let metric = row.metric
		(row.id): {
			// These two exact fixture signal rows carry no annotations,
			// deprecation, entity association or signal-owned wire provenance.
			for key, _ in metric if !list.Contains(
				["name", "instrument", "unit", "attributes", "requirement_level", "brief", "stability"], key,
				) {error("unsupported metric fixture wire field: \(key)")}
			if row.binding_order != list.SortStrings([for key, _ in metric.attributes {key}]) {
				error("fixture does not attest unsorted binding order")
			}
			id:         row.id
			name:       metric.name
			instrument: metric.instrument
			unit:       metric.unit
			attributes: [
				for key in row.binding_order {
					let physical = deepWirePhysicalRows[row.id][key]
					let identity = (#CatalogKey & {row: physical}).key
					base:              deepWireIndex[identity]
					requirement_level: metric.attributes[key].requirement_level
				},
			]
			if row.wire_requirement_explicit {requirement_level: metric.requirement_level}
			brief:     metric.brief
			stability: metric.stability
		}
	}
}
let deepWireRefinements = [for id in list.SortStrings([for id, _ in deepWireRefinementMap {id}]) {
	deepWireRefinementMap[id]
}]

producerBoundPublicationArtifacts: {
	manifest: {
		file_format: "manifest/2.0"
		schema_url:  deepWireSnapshot.schema_url
		description: deepMetricRoot.description
		dependencies: [for owner in deepWireSnapshot.direct {{schema_url: owner}}]
		stability:             "development"
		resolved_registry_uri: "resolved.yaml"
	}
	resolved: {
		file_format: "resolved/2.0"
		schema_url:  deepWireSnapshot.schema_url
		attribute_catalog: [for identity in deepWireIdentities {deepWireRowsByIdentity[identity]}]
		registry: {attributes: [], attribute_groups: [], spans: [], metrics: [], events: [], entities: []}
		refinements: {spans: [], metrics: deepWireRefinements, events: [], entities: []}
		dependencies: deepWireDependencies
	}
}

// This projection yields a value only, with no filesystem capability.
// Include the pins from the same CUE evaluation to bind the proof context.
producerBoundPublicationWire: {
	scope:                "pinned-local-fixture-wire-preview"
	publication_admitted: false
	producer_identity:    pinnedReport.producer_identity
	manifest:             yaml.Marshal(producerBoundPublicationArtifacts.manifest)
	resolved:             yaml.Marshal(producerBoundPublicationArtifacts.resolved)
}
