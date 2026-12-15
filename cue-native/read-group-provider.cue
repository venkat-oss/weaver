@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

readerMode:     *"leaf" | "transitive" @tag(group_mode)
requestedGroup: string & !=""          @tag(group)
groupManifest:  _
groupResolved:  _
_groupManifest: groupManifest & {
	file_format:           "manifest/2.0"
	schema_url:            #SchemaURL
	resolved_registry_uri: "resolved.yaml"
	if readerMode == "leaf" {dependencies: []}
	if readerMode == "transitive" {dependencies: [{schema_url: #SchemaURL & !=_groupManifest.schema_url, ...}]}
	...
}
_groupResolved: groupResolved & {
	file_format: "resolved/2.0"
	schema_url:  _groupManifest.schema_url
	if readerMode == "leaf" {dependencies: []}
	if readerMode == "transitive" {dependencies: [_groupManifest.dependencies[0].schema_url]}
	registry: {
		attribute_groups: [...{
			id: string
			attributes: [...{base: int & >=0, requirement_level: #Requirement}]
			...
		}]
		...
	}
	attribute_catalog: [...{key: string, ...}]
	...
}

// A leaf row is owned by its package. The transitive lane requires
// every requested member to be owned by the sole upstream dependency.
#GroupMemberRow: {
	#ResolvedAttributeDefinition...
	key: string & !=""
	if readerMode == "transitive" {provenance: source: 0}
}
_matchingGroups: [for group in _groupResolved.registry.attribute_groups if group.id == requestedGroup {group}]
_matchingGroups: [{...}]
_group: _matchingGroups[0]
_groupAdmitted: false & (#IsExcluded & {input: _group}).value
_shapeAdmitted: true & (len(_groupManifest.dependencies) == len(_groupResolved.dependencies))
_declaredIdentities: true & (
	[for field, url in groupManifest if field == "schema_url" {url}] == [_groupManifest.schema_url]) & (
	[for field, url in groupResolved if field == "schema_url" {url}] == [_groupManifest.schema_url])
_transitiveEvidence: [
	if readerMode == "transitive" {
		manifestPin: true & ([for k, v in groupManifest if k == "dependencies" {len(v)}] == [1])
		wirePin: true & ([for k, v in groupResolved if k == "dependencies" {len(v)}] == [1])
		memberIndices: [
			for ref in _group.attributes {
				true & ([for k, v in groupResolved.attribute_catalog[ref.base] if k == "provenance" {
					[for key, index in v if key == "source" {index}]
				}] == [[0]])
			},
		]
	},
]
_boundGroupRows: [
	for ref in _group.attributes {
		row:         _groupResolved.attribute_catalog[ref.base] & #GroupMemberRow
		requirement: ref.requirement_level
	},
]
_groupMemberKeys: [for item in _boundGroupRows {item.row.key}] & list.UniqueItems()

groupProviderProjection: {
	if !_groupAdmitted && _shapeAdmitted {
		dependencyInputs: groupProvider: #GroupProvider & {
			schema_url: _groupManifest.schema_url
			group:      requestedGroup
			if readerMode == "transitive" {member_schema_url: _groupResolved.dependencies[0]}
			attributes: {
				for i, key in _groupMemberKeys let item = _boundGroupRows[i] {
					(key): {
						for field, val in item.row if field != "key" && field != "provenance" {(field): val}
						requirement_level: item.requirement
						if readerMode == "leaf" {provenance: source: _groupManifest.schema_url}
						if readerMode == "transitive" {provenance: source: _groupResolved.dependencies[item.row.provenance.source]}
					}
				}
			}
		}
	}
}

groupProviderChecks: {manifest: _groupManifest, wire: _groupResolved, evidence: _transitiveEvidence, identities: _declaredIdentities}
