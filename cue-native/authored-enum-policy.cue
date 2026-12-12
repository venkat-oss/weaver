@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"encoding/json"
	"list"
	"strings"
)

// Only this check-only input tolerates repeated enum member IDs. It is not
// a registry source or a substitute for canonical resolution.
#EnumAuthoringAttribute: {
	key:          string & !=""
	annotations?: #AttributeAnnotations
	type:         #NamedAttributeType | #AuthoredEnumType
	stability:    #V2SignalStability
	brief:        string & !=""
	note?:        string
	deprecated?:  #V2Deprecation
	if (type & #AuthoredEnumType) != _|_ {
		examples?: #EnumValue | [...#EnumValue]
	}
	if (type & #NamedAttributeType) != _|_ {
		examples?: (#TypedAttributeExamples & {kind: type}).value
	}
}
#EnumAuthoringDocument: {
	file_format: "definition/2"
	attributes: [#EnumAuthoringAttribute, ...#EnumAuthoringAttribute]
	_keys: [for attr in attributes {attr.key}] & list.UniqueItems()
}
authoredEnumDocuments: [#EnumAuthoringDocument]
#AuthoredEnumCollisionSet: {
	key:      string
	enumType: #AuthoredEnumType
	let rows = [for member in enumType.members {
		id:       member.id
		constant: strings.Replace(member.id, ".", "_", -1)
		excluded: (#ConstantExcluded & {input: member}).value
		retired: member.deprecated != _|_
		value:   *(member.id) | #EnumValue
		for field, explicit in member if field == "value" {value: explicit}
	}]
	let findings = list.Concat([
		[for row in rows if len([for other in rows if other.id == row.id {true}]) > 1 {
			(#EnumCollisionFinding & {attribute: key, member: row.id
				text: "Member with id '\(row.id)' is defined more than once on attribute '\(key)'. Member ids must be unique."
			}).finding
		}],
		[for row in rows if !row.excluded
			if len([for other in rows if !other.excluded && other.constant == row.constant {true}]) > 1 {
				(#EnumCollisionFinding & {attribute: key, member: row.id
					text: "Member with constant name '\(row.constant)' (id '\(row.id)') is defined more than once on attribute '\(key)'. Member constant names must be unique."
				}).finding
			}],
		[for row in rows if !row.retired
			if len([for other in rows if !other.retired && other.value == row.value {true}]) > 1 {
				(#EnumCollisionFinding & {attribute: key, member: row.id
					text: "Member with value '\(row.value)' (id '\(row.id)') is defined more than once on attribute '\(key)'. Member values must be unique."
				}).finding
			}],
	])

	// Stock policy findings form a set; count authored rows first, and
	// then deduplicate identical complete findings, never equal member IDs.
	let distinct = {for finding in findings {(json.Marshal(finding)): finding}}
	value: [for finding in list.SortStrings([for encoded, _ in distinct {encoded}]) {distinct[finding]}]
}
authoredEnumCheck: {
	// Include the typed document in the private result so a valid enum
	// cannot emit partial findings when another declaration is invalid.
	validated: authoredEnumDocuments[0]
	findings: list.Concat([for attr in validated.attributes
		if (attr.type & #AuthoredEnumType) != _|_ {(#AuthoredEnumCollisionSet & {key: attr.key, enumType: attr.type}).value},
	])
}
