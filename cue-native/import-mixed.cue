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
	type:      #ScalarType | #ArrayType
	stability: "stable" | "development"
	brief:     string & !=""
	note?:     string
	examples?: (#TypedAttributeExamples & {kind: type}).value
}
#LegacyGroupBase: {
	id:        string & !=""
	brief:     string & !=""
	stability: "stable" | "development"
}
#LegacyAttributeGroup: {
	#LegacyGroupBase
	type: "attribute_group"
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
	type:        "metric"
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
#LegacyGroup: *#LegacyAttributeGroup | #LegacyPublicAttributeGroup | #LegacyMetricGroup | #LegacySpanGroup | #LegacyEventGroup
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
_mixedPaths: [for input in _mixedInputs {input.path}] & list.UniqueItems()
_legacyIDs: [
	for input in _mixedInputs
	for field, groups in input.definition if field == "groups"
	for group in groups {group.id},
] & list.MinItems(1) & list.UniqueItems()
// V1 extends is resolved against the exact raw ID, not a normalized alias.
_legacyPublicGroups: {
	for input in _mixedInputs
	for k, groups in input.validated if k == "groups"
	for group in groups for k, v in group if k == "visibility" && v == "public" {
		(group.id): group & #LegacyPublicAttributeGroup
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
					for k, v in attribute if k != "id" && k != "requirement_level" {(k): v}
				},
			]
			attribute_groups: [
				for group in file.groups for flag, visibility in group if flag == "visibility" && visibility == "public" {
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
mixedImport: registry: canonicalInput
mixedImportWithSources: mixedImport & {
	mixedInputSources: [for source in _mixedInputs {
		path:       source.path
		definition: source.definition
	}]
}
