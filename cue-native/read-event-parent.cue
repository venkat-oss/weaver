@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"encoding/json"
	"list"
)

// Decode published values, not authored syntax. The original canonical
// definitions are independent evidence and are not supplied by this reader.
requestedEvent: string & !="" @tag(event)
eventManifest:  _
eventResolved:  _

_eventManifest: eventManifest & {
	file_format:           "manifest/2.0"
	resolved_registry_uri: "resolved.yaml"
	schema_url:            #SchemaURL
	dependencies: [{schema_url: #SchemaURL & !=_eventManifest.schema_url, ...}]
	...
}
_eventPackage: eventResolved & {
	file_format: "resolved/2.0"
	schema_url:  _eventManifest.schema_url
	dependencies: [_eventManifest.dependencies[0].schema_url]
	registry: {
		events: [...{name: string, ...}]
		...
	}
	attribute_catalog: [...{key: string, ...}]
	...
}
#EventParentWire: {
	name:               string & !=""
	brief:              string & !=""
	note?:              string
	stability:          #EventStability
	requirement_level?: #SignalRequirement
	deprecated?:        #V2Deprecation
	annotations?:       #EventAnnotations
	entity_associations?: []
	attributes: [{base: int & >=0, requirement_level: #Requirement}, ...{base: int & >=0, requirement_level: #Requirement}]
}
#EventParentMemberWire: {
	#ResolvedAttributeDefinition
	key: string & !=""
	provenance: {source: 0}
}
_eventMatches: [for event in _eventPackage.registry.events if event.name == requestedEvent {event}]
_eventMatches: [#EventParentWire]
_eventParent: _eventMatches[0]
// Materialize the exact indexed wire row before schema unification. CUE
// 0.17.1 can otherwise leak optional fields from another catalog row with
// the same key when traversing the constrained list.
_eventBoundMembers: [
	for use in _eventParent.attributes {
		row:         json.Unmarshal(json.Marshal(eventResolved.attribute_catalog[use.base])) & #EventParentMemberWire
		requirement: use.requirement_level
	},
]
_eventBoundKeys: [for member in _eventBoundMembers {member.row.key}] & list.UniqueItems()

// Check identities and indexes from the original inputs; constraints
// must not manufacture an absent source URL or absent provenance.
eventParentChecks: {
	manifest: _eventManifest
	wire:     _eventPackage
	identities: true &
		([for k, url in eventManifest if k == "schema_url" {url}] == [_eventManifest.schema_url]) &
		([for k, url in eventResolved if k == "schema_url" {url}] == [_eventManifest.schema_url]) &
		([for k, items in eventManifest if k == "dependencies" {for dep in items {dep.schema_url}}] == [_eventManifest.dependencies[0].schema_url]) &
		([for k, urls in eventResolved if k == "dependencies" {urls}] == [[_eventManifest.dependencies[0].schema_url]])
	memberIndices: [
		for ref in _eventParent.attributes {
			true & ([for k, v in eventResolved.attribute_catalog[ref.base] if k == "provenance" {
				[for field, index in v if field == "source" {index}]
			}] == [[0]])
		},
	]
}

eventParentReadback: dependencyInputs: eventParentSnapshot: #PublishedEventParent & {
	schema_url:        _eventManifest.schema_url
	member_schema_url: _eventPackage.dependencies[0]
	explicit_requirement: {for k, v in _eventParent if k == "requirement_level" {(k): v}}
	resolved: {
		for k, v in _eventParent if !list.Contains(["entity_associations", "attributes", "requirement_level"], k) {(k): v}
		requirement_level: *"recommended" | #SignalRequirement
		explicit_requirement
		attributes: {
			for i, key in _eventBoundKeys let member = _eventBoundMembers[i] {
				(key): {
					for k, v in member.row if k != "key" && k != "provenance" {(k): v}
					requirement_level: member.requirement
					provenance: source: _eventPackage.dependencies[member.row.provenance.source]
				}
			}
		}
	}
}
