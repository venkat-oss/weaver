@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"encoding/json"
	"list"
)

// A named refinement and its embedded runtime event name are different
// identities. This reader does not enumerate import candidates.
requestedEventRefinement: string & !="" @tag(refinement)
refinementManifest:       _
refinementResolved:       _

#EventRefinementProvenanceWire: {source: int & >=0}
#EventRefinementBindingWire: {
	base:              int & >=0
	requirement_level: #Requirement
}
#EventRefinementWire: {
	id:                 string & !=""
	name:               string & !=""
	brief:              string & !=""
	note?:              string
	stability:          #EventStability
	requirement_level?: #SignalRequirement
	deprecated?:        #V2Deprecation
	annotations?:       #EventAnnotations
	attributes?: [#EventRefinementBindingWire, ...#EventRefinementBindingWire]
	provenance?: #EventRefinementProvenanceWire
}
#EventRefinementMemberWire: {
	#ResolvedAttributeDefinition...
	key:         string & !=""
	provenance?: #EventRefinementProvenanceWire
}

_manifestRefinementDependencyLists: [
	for k, v in refinementManifest if k == "dependencies" {v},
] & ([] | [[...{schema_url: #SchemaURL, ...}]])
_wireRefinementDependencyLists: [
	for k, v in refinementResolved if k == "dependencies" {v},
] & ([] | [[...#SchemaURL]])
_manifestRefinementDeps: [for deps in _manifestRefinementDependencyLists for d in deps {d.schema_url}]
_wireRefinementDeps: [for deps in _wireRefinementDependencyLists for url in deps {url}]
_wireRefinementDeps: [] | [#SchemaURL & !=refinementManifest.schema_url]
_wireRefinementDeps: _manifestRefinementDeps

_refinementBases: [
	for row in list.Concat([refinementResolved.registry.events]) if row.name == requestedEventRefinement {row.name},
]
// Stock mirrors base events into the refinement index. This scope admits
// only IDs that aren't base event names, never the synthetic base rows.
_refinementBases: []
_refinementMatches: [
	for row in list.Concat([refinementResolved.refinements.events]) if row.id == requestedEventRefinement {
		json.Unmarshal(json.Marshal(row))
	},
]
_refinementMatches: [#EventRefinementWire]
_refinementRow: _refinementMatches[0]

// Absence means locally defined. An explicit but malformed index is not
// equivalent to absence; out-of-range indexes fail normal CUE indexing.
#EventRefinementOrigin: {
	local_url: #SchemaURL
	dep_urls: [...#SchemaURL]
	row: {...}
	let refs = [for field, v in row if field == "provenance" {v}]
	source: #SchemaURL
	if len(refs) == 0 {
		source: local_url
	}
	if len(refs) == 1 {
		let index = refs[0].source & int & >=0
		source: dep_urls[index]
	}
}

_refinementMembers: [
	for field, bindings in _refinementRow if field == "attributes" for binding in bindings {
		// Isolate the exact indexed row before unifying; different rows can
		// bind the same attribute key with different metadata.
		let raw = json.Unmarshal(json.Marshal(refinementResolved.attribute_catalog[binding.base]))
		row:         raw & #EventRefinementMemberWire
		requirement: binding.requirement_level
		origin: (#EventRefinementOrigin & {
			local_url: refinementManifest.schema_url
			dep_urls:  _wireRefinementDeps
			row:       raw
		}).source
	},
]
_refinementBindingKeys: [for member in _refinementMembers {member.row.key}] & list.UniqueItems()

// Validate package identities explicitly: exporting the selected projection
// alone does not force evaluation of unrelated or hidden CUE fields.
eventRefinementChecks: true &
	(refinementManifest.file_format == "manifest/2.0") &
	(refinementManifest.resolved_registry_uri == "resolved.yaml") &
	(refinementResolved.file_format == "resolved/2.0") &
	(refinementManifest.schema_url == refinementResolved.schema_url) &
	(len(_refinementBases) == 0) &
	(len(list.Concat([refinementResolved.attribute_catalog])) >= 0) &
	(_wireRefinementDeps == _manifestRefinementDeps)

eventRefinementReadback: {
	dependencyInputs: eventRefinementSnapshot: #PublishedEventRefinementSnapshot & {
		schema_url:   refinementManifest.schema_url
		dependencies: _wireRefinementDeps
		id:           _refinementRow.id
		signal_source: (#EventRefinementOrigin & {
			local_url: refinementManifest.schema_url
			dep_urls:  _wireRefinementDeps
			row:       _refinementRow
		}).source
		explicit_requirement: {
			for k, v in _refinementRow if k == "requirement_level" {(k): v}
		}
		binding_order: _refinementBindingKeys
		resolved: {
			for k, v in _refinementRow if !list.Contains(["id", "attributes", "provenance", "requirement_level"], k) {(k): v}
			requirement_level: *"recommended" | #SignalRequirement
			explicit_requirement
			attributes: {
				for i, key in _refinementBindingKeys let member = _refinementMembers[i] {
					(key): {
						for k, v in member.row if k != "key" && k != "provenance" {(k): v}
						requirement_level: member.requirement
						provenance: source: member.origin
					}
				}
			}
		}
	}
}
