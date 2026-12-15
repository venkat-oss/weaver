@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"encoding/json"
	"list"
)

eventCatalogManifest: _
eventCatalogResolved: _

#PublishedBaseEventWire: {
	name:               string & !=""
	brief:              string & !=""
	note?:              string
	stability:          #EventStability
	requirement_level?: #SignalRequirement
	deprecated?:        #V2Deprecation
	annotations?:       #EventAnnotations
	attributes?: [{base: int & >=0, requirement_level: #Requirement}, ...{base: int & >=0, requirement_level: #Requirement}]
}

_eventCatalogWireRows: [
	for row in list.Concat([eventCatalogResolved.registry.events]) {
		json.Unmarshal(json.Marshal(row)) & #PublishedBaseEventWire
	},
]
_eventCatalogWireNames: [for row in _eventCatalogWireRows {row.name}] & list.UniqueItems()
_eventCatalogManifestDeps: [
	for k, deps in eventCatalogManifest if k == "dependencies" {deps},
] & ([] | [[]])
_eventCatalogWireDeps: [
	for k, deps in eventCatalogResolved if k == "dependencies" {deps},
] & ([] | [[]])

eventCatalogChecks: true &
	(eventCatalogManifest.file_format == "manifest/2.0") &
	(eventCatalogManifest.resolved_registry_uri == "resolved.yaml") &
	(eventCatalogResolved.file_format == "resolved/2.0") &
	(eventCatalogManifest.schema_url == eventCatalogResolved.schema_url) &
	(len(_eventCatalogManifestDeps) <= 1) &
	(len(_eventCatalogWireDeps) <= 1) &
	(len(list.Concat([eventCatalogResolved.attribute_catalog])) >= 0)

eventCatalogReadback: dependencyInputs: eventImportCatalog: #EventImportCatalog & {
	schema_url: eventCatalogManifest.schema_url
	events: {
		for i, eventName in _eventCatalogWireNames {
			let event = _eventCatalogWireRows[i]
			let members = [
				for field, bindings in event if field == "attributes" for binding in bindings {
					row: json.Unmarshal(json.Marshal(eventCatalogResolved.attribute_catalog[binding.base])) & {#ResolvedAttributeDefinition..., key: string & !=""}
					requirement: binding.requirement_level
				},
			]
			let keys = [for member in members {member.row.key}] & list.UniqueItems()
			(eventName): {
				binding_order: keys & list.SortStrings(keys)
				explicit_requirement: {for field, value in event if field == "requirement_level" {(field): value}}
				resolved: {
					for field, value in event if field != "requirement_level" && field != "attributes" {(field): value}
					requirement_level: *"recommended" | #SignalRequirement
					explicit_requirement
					attributes: {
						for index, key in keys let member = members[index] {
							(key): {
								for field, value in member.row if field != "key" {(field): value}
								requirement_level: member.requirement
								provenance: source: eventCatalogManifest.schema_url
							}
						}
					}
				}
			}
		}
	}
}
