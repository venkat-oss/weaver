// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

requestedGroup: string & !="" @tag(group)
groupManifest: {
	file_format:           "manifest/2.0"
	schema_url:            #SchemaURL
	resolved_registry_uri: "resolved.yaml"
	dependencies: []
	...
}
groupResolved: {
	file_format: "resolved/2.0"
	schema_url:  groupManifest.schema_url
	dependencies: []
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

// This reader accepts a dependency-free package only. A catalog row's
// missing source then means the package itself, not the consumer.
#LeafGroupMember: {
	#ResolvedAttributeDefinition
	key: string & !=""
}
_matchingGroups: [for group in groupResolved.registry.attribute_groups if group.id == requestedGroup {group}]
_matchingGroups: [{...}]
_group: _matchingGroups[0]
_groupAdmitted: false & (#IsExcluded & {input: _group}).value
_boundGroupRows: [
	for ref in _group.attributes {
		row:         groupResolved.attribute_catalog[ref.base] & #LeafGroupMember
		requirement: ref.requirement_level
	},
]
_groupMemberKeys: [for item in _boundGroupRows {item.row.key}] & list.UniqueItems()

groupProviderProjection: {
	if !_groupAdmitted {
		dependencyInputs: groupProvider: #GroupProvider & {
			schema_url: groupManifest.schema_url
			group:      requestedGroup
			attributes: {
				for i, key in _groupMemberKeys let item = _boundGroupRows[i] {
					(key): {
						for field, val in item.row if field != "key" {(field): val}
						requirement_level: item.requirement
						provenance: source: groupManifest.schema_url
					}
				}
			}
		}
	}
}
