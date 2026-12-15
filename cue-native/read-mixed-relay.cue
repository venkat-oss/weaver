@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"encoding/json"
	"list"
)

relayManifest: _
relayWire:     _
leafManifest:  _
leafWire:      _
relayKind:     "metrics" | "events" @tag(kind)

let relayURL = relayManifest.schema_url & #DependencyGraphURL
let leafURL = leafManifest.schema_url & #DependencyGraphURL & !=relayURL
let scopeOtherKind = {
	if relayKind == "metrics" {"events"}
	if relayKind == "events" {"metrics"}
}
let sourceBinding = {source: 0}

#RelayWireBinding: {
	base:              int & >=0
	requirement_level: #Requirement
}
#RelayWireShared: {
	name:               string & !=""
	brief:              string & !=""
	note?:              string
	stability:          "stable" | "development"
	requirement_level?: #SignalRequirement
	deprecated?:        #V2Deprecation
	annotations?:       #DependencyExclusion
	attributes?: [...#RelayWireBinding]
	provenance?: {source: int & >=0}
}
#RelayWireEvent: #RelayWireShared
#RelayWireMetric: {
	#RelayWireShared...
	instrument: #Instrument
	unit:       string & !=""
}
#RelayWireAttribute: {
	#ResolvedAttributeDefinition...
	key: string & !=""
	provenance?: {source: int & >=0}
}
#RelayRow: {
	id:    string & !=""
	owner: #DependencyGraphURL
	payload: {
		name: id
		attributes: [string & !=""]: #ResolvedAttributeUse
		...
	}
	explicit_requirement: {requirement_level?: #SignalRequirement}
}

#OwnRelayBaseRows: {
	wire:     _
	kind:     "metrics" | "events"
	owner:    #DependencyGraphURL
	imported: bool
	let owningURL = owner
	let typedEvents = [
		for raw in wire.registry.events {
			json.Unmarshal(json.Marshal(raw)) & #RelayWireEvent
		},
	]
	let typedMetrics = [
		for raw in wire.registry.metrics {
			json.Unmarshal(json.Marshal(raw)) & #RelayWireMetric
		},
	]
	let sourceRows = {
		if kind == "events" {typedEvents}
		if kind == "metrics" {typedMetrics}
	}
	let ids = [for row in sourceRows {row.name}] & list.UniqueItems()
	rows: {
		for i, rowID in ids {
			let row = sourceRows[i]
			let rowSource = [for key, value in row if key == "provenance" {value}]
			let members = [
				for key, bindings in row if key == "attributes" for binding in bindings {
					payload:     json.Unmarshal(json.Marshal(wire.attribute_catalog[binding.base])) & #RelayWireAttribute
					requirement: binding.requirement_level
				},
			]
			let keys = [for member in members {member.payload.key}] & list.UniqueItems()
			(rowID): #RelayRow & {
				id:    rowID
				owner: owningURL
				explicit_requirement: {for key, value in row if key == "requirement_level" {(key): value}}
				payload: {
					for key, value in row if !list.Contains(["provenance", "attributes", "requirement_level"], key) {(key): value}
					requirement_level: *"recommended" | #SignalRequirement
					explicit_requirement
					attributes: {
						for j, bindingKey in keys {
							let member = members[j]
							(bindingKey): #ResolvedAttributeUse & {
								for key, value in member.payload if key != "key" && key != "provenance" {(key): value}
								requirement_level: member.requirement
								provenance: source: owningURL
							}
						}
					}
				}
				// Validation must be demanded by the caller before exposing rows.
				if rowSource != _sourceExpected {
					error("signal does not originate in the pinned relay leaf: \(rowID)")
				}
				if keys != list.SortStrings(keys) {
					error("unsupported noncanonical binding order: \(rowID)")
				}
				for binding in members {
					if [for key, value in binding.payload if key == "provenance" {value}] != _sourceExpected {
						error("attribute does not originate in the pinned relay leaf: \(binding.payload.key)")
					}
				}
			}
		}
	}
	_sourceExpected: {
		if imported {[sourceBinding]}
		if !imported {[]}
	}
}

let relayRows = (#OwnRelayBaseRows & {wire: relayWire, kind: relayKind, owner: leafURL, imported: true}).rows
let leafRows = (#OwnRelayBaseRows & {wire: leafWire, kind: relayKind, owner: leafURL, imported: false}).rows

relayCatalogChecks: {
	relayVersion:     "manifest/2.0" & relayManifest.file_format
	leafVersion:      "manifest/2.0" & leafManifest.file_format
	relayWireVersion: "resolved/2.0" & relayWire.file_format
	leafWireVersion:  "resolved/2.0" & leafWire.file_format
	relayURI:         "resolved.yaml" & relayManifest.resolved_registry_uri
	leafURI:          "resolved.yaml" & leafManifest.resolved_registry_uri
	relayPin:         relayURL & relayWire.schema_url
	leafPin:          leafURL & leafWire.schema_url
	relayDirect: [leafURL] & [for dep in relayManifest.dependencies {dep.schema_url}]
	relayClosure: [leafURL] & relayWire.dependencies
	leafDirect: [] & [for k, deps in leafManifest if k == "dependencies" for dep in deps {dep.schema_url}]
	leafClosure: [] & [for k, deps in leafWire if k == "dependencies" for dep in deps {dep}]
	noOppositeBaseRows: [] & relayWire.registry[scopeOtherKind]
	// Require every published base row to equal the leaf's normalized row;
	// missing rows are okay because the relay chose its own export subset.
	leafAgreement: {
		for id, row in relayRows {
			(id): true & (row == leafRows[id])
		}
	}
}

relayCatalog: #MixedRelayCatalog & {
	if len(json.Marshal(relayCatalogChecks)) > 0 {
		schema_url: relayURL
		kind:       relayKind
		direct: [leafURL]
		wire_closure: [leafURL]
		rows: relayRows
	}
}
