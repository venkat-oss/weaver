// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"list"
	"strings"
)

// Scoped local definitions, base signals, and one public group extension.
// A V1 group identifier is not a published V2 group identifier.
#LegacyAttribute: {
	id:        string & !=""
	type:      #ScalarType | #ArrayType | #EnumType
	stability: "stable" | "development"
	brief:     string & !=""
	note?:     string
	role?:     #LegacyAttributeRole
	examples?: (#TypedAttributeExamples & {kind: type}).value
}
#LegacyGroupBase: {
	id:        string & !=""
	brief:     string & !=""
	stability: "stable" | "development"
}
#LegacyAttributeGroup: {
	id:            string & !=""
	brief:         string & !=""
	type:          "attribute_group"
	display_name?: string
	stability?:    "stable" | "development"
	// Stock's private registry.* wrappers are metadata-only and may omit
	// stability; non-wrapper declarations retain their earlier constraint.
	if id !~ "^registry\\." {
		stability!: "stable" | "development"
	}
	attributes: [#LegacyAttribute, ...#LegacyAttribute]
}
#LegacyPublicGroupAttribute: {
	#LegacyAttribute
	requirement_level: #Requirement
}
#MixedGroupAttributeRef: {
	ref:                string & !=""
	requirement_level?: #Requirement
	note?:              string
	examples?:          #Examples
}
#LegacyPublicGroupHeader: {
	#LegacyGroupBase
	type:        "attribute_group"
	visibility!: "public"
	note?:       string
}
#LegacyPublicGroupDefinition: {
	#LegacyPublicGroupHeader
	attributes: [#LegacyPublicGroupAttribute, ...#LegacyPublicGroupAttribute]
}
#LegacyPublicGroupExtension: {
	#LegacyPublicGroupHeader
	extends: string & !=""
	attributes: *[] | [...#MixedGroupAttributeRef]
}
#LegacyPublicAttributeGroup: #LegacyPublicGroupDefinition | #LegacyPublicGroupExtension
#LegacyMetricGroup: {
	#LegacyGroupBase
	type:         "metric"
	annotations?: #MetricPolicyAnnotations
	entity_associations?: [...string & !=""]
	note?:       string
	metric_name: string & !=""
	instrument:  #Instrument
	unit:        string & !=""
	attributes: *[] | [...{
		ref:               string & !=""
		requirement_level: #Requirement
		note?:             string
		examples?:         #Examples
	}]
}
#MixedAttributeReference: {
	ref:               string & !=""
	requirement_level: #Requirement
	note?:             string
	examples?:         #Examples
}
#MixedSpanAttributeReference: {
	#MixedAttributeReference
	sampling_relevant?: bool
}
#LegacySpanGroup: {
	#LegacyGroupBase
	type:               "span"
	span_kind:          #SpanKind
	name?:              string
	note?:              string
	requirement_level?: #SignalRequirement
	attributes: *[] | [...#MixedSpanAttributeReference]
}
#LegacyEventGroup: {
	#LegacyGroupBase
	type:               "event"
	name:               string & !=""
	note?:              string
	requirement_level?: #SignalRequirement
	attributes: *[] | [...#MixedAttributeReference]
}

// V1 roles, not requirements or attribute names, declare identity. A role
// on the bound use overrides the role on its (unique) V1 definition.
#LegacyAttributeRole: "identifying" | "descriptive"
#LegacyEntityRef: {
	ref:                string & !=""
	role?:              #LegacyAttributeRole
	requirement_level?: #Requirement
	note?:              string
	examples?:          #Examples
}
#LegacyEntityGroup: {
	#LegacyGroupBase
	type:  "entity"
	name:  string & !=""
	note?: string
	attributes: [#LegacyEntityRef, ...#LegacyEntityRef]
}
#LegacyEntityBinding: {
	authored: #LegacyEntityRef
	definitionRoles: [string]: #LegacyAttributeRole
	let key = authored.ref
	let roles = [for k, role in authored if k == "role" {role}]
	let inherited = [for k, role in definitionRoles if k == key {role}]
	isIdentifying: list.Concat([roles, inherited, ["descriptive"]])[0] == "identifying"
	// Preserve the earlier fail-closed rule for roleful binding metadata the
	// scoped identity projection does not represent.
	if isIdentifying {
		identityRef: {
			ref: key
			for k, value in authored if k == "requirement_level" && value != "required" {
				ref: error("unsupported V1 identifying attribute requirement for \(key)")
			}
			if len([for k, _ in authored if k == "note" || k == "examples" {k}]) > 0 {
				ref: error("unsupported V1 identifying attribute overlay for \(key)")
			}
		}
	}
	projected: {for k, v in authored if k != "role" {(k): v}}
}
#LegacyEntityShape: {
	entity: #LegacyEntityGroup
	definitionRoles: [string]: #LegacyAttributeRole
	// Only the exact base ID/name relationship is admitted.
	baseType: entity.name & strings.TrimPrefix(entity.id, "entity.")
	let roleIndex = definitionRoles
	let bindings = [for use in entity.attributes {
		#LegacyEntityBinding
		authored:        use
		definitionRoles: roleIndex
	}]
	identity: [for binding in bindings if binding.isIdentifying {binding.identityRef}]
	description: [for binding in bindings if !binding.isIdentifying {binding.projected}]
}
#LegacyGroup: *#LegacyAttributeGroup | #LegacyPublicAttributeGroup | #LegacyMetricGroup | #LegacySpanGroup | #LegacyEventGroup | #LegacyEntityGroup
#LegacySource: {
	file_format?: "definition/1"
	groups: [#LegacyGroup, ...#LegacyGroup]
}

#MixedV2Source: {
	file_format: "definition/2"
	attributes: *[] | [...{
		key:       string & !=""
		type:      #ScalarType | #ArrayType
		stability: "stable" | "development"
		brief:     string & !=""
		note?:     string
		examples?: (#TypedAttributeExamples & {kind: type}).value
	}]
	metrics: *[] | [...{
		name:               string & !=""
		instrument:         #Instrument
		unit:               string & !=""
		brief:              string & !=""
		stability:          "stable" | "development"
		requirement_level?: #SignalRequirement
		attributes: *[] | [...{
			ref:               string & !=""
			requirement_level: #Requirement
			note?:             string
			examples?:         #Examples
		}]
	}]
	spans: *[] | [...{
		type: string & !=""
		kind: #SpanKind
		name: {note: string & !=""}
		brief:              string & !=""
		note?:              string
		stability:          "stable" | "development"
		requirement_level?: #SignalRequirement
		attributes: *[] | [...#MixedSpanAttributeReference]
	}]
	events: *[] | [...{
		name:               string & !=""
		brief:              string & !=""
		note?:              string
		stability:          "stable" | "development"
		requirement_level?: #SignalRequirement
		attributes: *[] | [...#MixedAttributeReference]
	}]
}

// The loader supplies one manifest-free YAML definition per numbered input.
// Keep authored source identity separate from the canonical schema owner.
mixedSources: [string]: [string]: [{...}]
_mixedInputs: [
	for ordinal in list.SortStrings([for name, _ in mixedSources {name}])
	for sourcePath, document in mixedSources[ordinal] {
		path:       sourcePath
		definition: document[0]
		validated:  definition & (#MixedV2Source | #LegacySource)
		versions: [for k, v in document[0] if k == "file_format" {v}]
	},
]
_mixedRetainsAuthoredSources: *false | true
_mixedLegacyDisplayNames: [
	for input in _mixedInputs
	for k, groups in input.definition if k == "groups"
	for group in groups for key, _ in group if key == "display_name" {group.id},
]
if len(_mixedLegacyDisplayNames) > 0 && !_mixedRetainsAuthoredSources {
	_mixedDisplayNameLoss: error("V1 attribute group display_name is source-only; rerun with --with-sources")
}
_mixedPaths: [for input in _mixedInputs {input.path}] & list.UniqueItems()
_legacyIDs: [
	for input in _mixedInputs
	for field, groups in input.definition if field == "groups"
	for group in groups {group.id},
] & list.MinItems(1) & list.UniqueItems()
// Record authored roles from the V1 definition, independently of V2
// canonical attributes, which do not carry these authoring fields.
_legacyDefinitionRoleRows: [
	for input in _mixedInputs
	for field, groups in input.definition if field == "groups"
	for group in groups if group.type == "attribute_group"
	for key, attrs in group if key == "attributes"
	for attr in attrs for field, role in attr if field == "role" {
		key:   attr.id
		value: role
	},
]
_legacyDefinitionRoles: {
	for row in _legacyDefinitionRoleRows {(row.key): row.value}
}
_legacyAuthoredRolePath: [
	for input in _mixedInputs
	for field, groups in input.definition if field == "groups"
	for group in groups if group.type == "attribute_group" || group.type == "entity"
	for key, attrs in group if key == "attributes"
	for attr in attrs for field, _ in attr if field == "role" {input.path},
]
if len(_legacyAuthoredRolePath) > 0 && !_mixedRetainsAuthoredSources {
	_mixedRoleLoss: error("V1 attribute role is source-only; rerun with --with-sources")
}
_legacyEntityShapes: {
	for input in _mixedInputs
	for field, groups in input.definition if field == "groups"
	for i, group in groups if group.type == "entity" {
		(group.id): #LegacyEntityShape & {
			entity:          input.validated.groups[i]
			definitionRoles: _legacyDefinitionRoles
		}
	}
}
_legacyDemotions: [
	for input in _mixedInputs
	for field, groups in input.definition if field == "groups"
	for group in groups if group.type == "entity"
	if len(_legacyEntityShapes[group.id].identity) == 0 {
		code:        "EntityConvertedToAttributeGroup"
		group_id:    group.id
		source_path: input.path
	},
]
// V1 extends is resolved against the exact raw ID, not a normalized alias.
_legacyPublicGroups: {
	for input in _mixedInputs
	for field, groups in input.definition if field == "groups"
	for i, rawGroup in groups for k, v in rawGroup if k == "visibility" && v == "public" {
		(rawGroup.id): input.validated.groups[i] & #LegacyPublicAttributeGroup
	}
}
#LegacyParentGroupInclusion: {
	children:  _
	rawParent: string
	let parent = children[rawParent]
	value: {
		if len([for k, _ in parent if k == "extends" {k}]) > 0 {
			error("nested legacy public group extension is not supported: \(rawParent)")
		}
		ref_group: strings.TrimPrefix(parent.id, "attribute_group.")
	}
}
_normalizedSources: [
	for input in _mixedInputs {
		#V2Source
		file_format: "definition/2"
		if list.Contains(input.versions, "definition/2") {
			attributes: input.validated.attributes
			metrics:    input.validated.metrics
			spans:      input.validated.spans
			events:     input.validated.events
		}
		if !list.Contains(input.versions, "definition/2") {
			let file = input.validated & #LegacySource
			attributes: [
				for group in file.groups if group.type == "attribute_group"
				for attribute in group.attributes for field, id in attribute if field == "id" {
					key: id
					for k, v in attribute if k != "id" && k != "requirement_level" && k != "role" {(k): v}
				},
			]
			attribute_groups: list.Concat([[
				for i, rawGroup in input.definition.groups for flag, visibility in rawGroup if flag == "visibility" && visibility == "public" {
					let group = file.groups[i] & #LegacyPublicAttributeGroup
					id:         strings.TrimPrefix(group.id, "attribute_group.")
					visibility: "public"
					for k, v in group if k == "brief" || k == "stability" || k == "note" {(k): v}
					attributes: list.Concat([
						[for k, parentID in group if k == "extends" {
							(#LegacyParentGroupInclusion & {children: _legacyPublicGroups, rawParent: parentID}).value
						}],
						[for attribute in group.attributes {
							for k, id in attribute if k == "id" {
								ref:               id
								requirement_level: attribute.requirement_level
							}
							for k, _ in attribute if k == "ref" {attribute}
						}],
					])
				},
			], [
				for entity in file.groups if entity.type == "entity"
				let shape = _legacyEntityShapes[entity.id]
				if len(shape.identity) == 0 && shape.baseType != "" {
					// Stock preserves the raw ID, not the entity name.
					// import-v2's list uniqueness rejects normalized
					// public-group collisions before any output.
					id:         entity.id
					visibility: "public"
					for k, v in entity if k == "brief" || k == "note" || k == "stability" {(k): v}
					attributes: shape.description
				},
			]])
			entities: [
				for entity in file.groups if entity.type == "entity"
				let shape = _legacyEntityShapes[entity.id]
				if len(shape.identity) > 0 {
					type: shape.baseType
					for k, v in entity if k == "brief" || k == "note" || k == "stability" {(k): v}
					identity:    shape.identity
					description: shape.description
				},
			]
			metrics: [
				for group in file.groups if group.type == "metric" {
					name: group.metric_name
					for k, v in group if k != "id" && k != "type" && k != "metric_name" {(k): v}
				},
			]
			spans: [
				for group in file.groups if group.type == "span" {
					// Strip only the leading legacy namespace. A string V1
					// name documents naming; braces there are not templates.
					type: strings.TrimPrefix(group.id, "span.")
					kind: group.span_kind
					name: {for k, v in group if k == "name" {note: v}}
					for k, v in group if k != "id" && k != "type" && k != "span_kind" && k != "name" {(k): v}
				},
			]
			events: [
				for group in file.groups if group.type == "event" {
					// Event identity is the authored name, never the group ID.
					for k, v in group if k != "id" && k != "type" {(k): v}
				},
			]
		}
	},
]

// Accumulate declarations before projecting to dictionaries. A per-file
// projection would silently coalesce identical declarations across files.
source: {
	file_format: "definition/2"
	for k, _ in #V2Source if k != "file_format" {
		(k): list.Concat([for entry in _normalizedSources {entry[k]}])
	}
}

// The snapshot is an opt-in sidecar for retaining authored distinctions that
// cannot be recovered from a package (such as source files and V1 group IDs).
let canonicalInput = registry
mixedImport: {
	registry: canonicalInput
	if len(_legacyDemotions) > 0 {mixedImportDiagnostics: _legacyDemotions}
}
mixedImportWithSources: mixedImport & {
	mixedInputSources: [for source in _mixedInputs {
		path:       source.path
		definition: source.definition
	}]
}
