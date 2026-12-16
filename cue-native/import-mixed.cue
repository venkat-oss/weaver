@version(v0.18.0)

// SPDX-License-Identifier: Apache-2.0

package registry

// A spread assembles a destination field without transferring closure from
// the source struct at that field. A bare value in a comprehension instead
// retains its own closure. Keep these roles distinct when projecting rows.

import (
	"encoding/json"
	"list"
	"strings"
)

// V1 structured deprecations may omit their note. Keep the
// authored shape in the sidecar and use stock defaults in V2 projections.
// The old text shorthand emits an unsupported "unspecified" wire reason
// in stock V1 conversion, so this importer rejects it.
#LegacyStructuredDeprecation: {
	reason:     "renamed"
	renamed_to: string & !=""
	note?:      string
} | {
	reason: "obsoleted" | "uncategorized"
	note?:  string
}
#NormalizeLegacyStructuredDeprecation: {
	input: #LegacyStructuredDeprecation
	value: #V2Deprecation & {reason: input.reason}
	if input.reason == "renamed" {
		value: {
			renamed_to: input.renamed_to...
		}
	}
	for k, v in input if k == "note" {
		value: {
			note: v...
		}
	}
	if input.reason != "renamed" && input.note == _|_ {
		let notes = {obsoleted: "Obsoleted.", uncategorized: "Uncategorized."}
		value: {
			note: notes[input.reason]...
		}
	}
}

// Some historical V1 attribute declarations pair the uncategorized reason
// with a prose renamed_to value, which is not a rename target. Stock omits
// that value from V2 wire. Preserve it only as explicit authored source data;
// the canonical deprecation remains the typed uncategorized alternative.
#LegacyAttributeDeprecation: *#LegacyStructuredDeprecation | {
	reason:     "uncategorized"
	renamed_to: string & !=""
}

// The V1 source can omit a structured enum-member deprecation note.
// Resolve that default only in the projected canonical type.
#LegacyAttributeType: #NamedAttributeType | {
	members: [...{
		annotations?: {code_generation?: #CodeGenerationExclusion}
		id:           string & !=""
		value?:       #EnumValue
		stability:    #V2SignalStability
		brief?:       string
		note?:        string
		deprecated?:  #LegacyStructuredDeprecation
	}]
}
#NormalizeLegacyAttributeType: {
	input: #LegacyAttributeType
	value: #AttributeType
	if (input & #NamedAttributeType) != _|_ {
		value: (input & #NamedAttributeType)...
	}
	if (input & {members: [...]}) != _|_ {
		value: members: [
			for member in input.members {
				for k, v in member if k != "deprecated" {
					(k): v...
				}
				for k, v in member if k == "deprecated" {
					deprecated: (#NormalizeLegacyStructuredDeprecation & {
						input: v...
					}).value...
				}
			}
		]
	}
}

// Scoped local definitions, base signals, and one public group extension.
// A V1 group identifier is not a published V2 group identifier.
#LegacyAttribute: {
	id:          string & !=""
	type:        #LegacyAttributeType
	stability:   #V2SignalStability
	brief:       string & !=""
	note?:       string
	deprecated?: #LegacyAttributeDeprecation
	role?:       #LegacyAttributeRole
	examples?:   (#TypedAttributeExamples & {kind: (#NormalizeLegacyAttributeType & {input: type}).value}).value

	annotations?: #AttributeUseAnnotations
}
#LegacyGroupIdentity: {
	id:    string & !=""
	brief: string & !=""
}
#LegacyGroupBase: {
	#LegacyGroupIdentity...
	stability: "stable" | "development"
}
#LegacyAttributeGroup: {
	id:            string & !=""
	brief:         string & !=""
	type:          "attribute_group"
	display_name?: string
	stability?:    "stable" | "development" | "release_candidate"
	// Stock's private registry.* wrappers are metadata-only and may omit
	// stability or use transitional values. Non-wrapper declarations retain
	// their earlier constraint.
	if id !~ "^registry\\." {
		stability!: "stable" | "development"
	}
	attributes: [#LegacyAttribute, ...#LegacyAttribute]
}
#LegacyPublicGroupAttribute: {
	#LegacyAttribute...
	requirement_level: #Requirement
}
#MixedGroupAttributeRef: {
	ref:                string & !=""
	requirement_level?: #Requirement
	note?:              string
	examples?:          #Examples
}

// Reference-only groups with no public visibility are V1 inheritance helpers.
// Keep their exact raw IDs in the internal group graph. Source-only metadata is
// retained in the authored sidecar, not turned into a public group declaration.
#LegacyPrivateHelper: {
	id~(ID):    string & !=""
	type:       "attribute_group"
	brief:      string & !=""
	note?:      string
	stability?: #V2SignalStability
	extends?:   string & !=""
	attributes: *[] | [...__closeAll({
		#MixedGroupAttributeRef...
		annotations?:       #AttributeUseAnnotations
		ref~(Ref):          string
		brief?:             string & !=""
		sampling_relevant?: bool
		// Only the original V1 URL private helper carries this source-only tag.
		if ID == "url" {
			if Ref == "url.full" || Ref == "url.query" {
				tag?: "sensitive-information"
			}
		}
	})]
}
#LegacyPublicGroupHeader: {
	#LegacyGroupBase...
	type:        "attribute_group"
	visibility!: "public"
	note?:       string
}
#LegacyPublicGroupDefinition: {
	#LegacyPublicGroupHeader...
	attributes: [#LegacyPublicGroupAttribute, ...#LegacyPublicGroupAttribute]
}
#LegacyPublicGroupExtension: {
	#LegacyPublicGroupHeader...
	extends:    string & !=""
	attributes: *[] | [...#MixedGroupAttributeRef]
}
#LegacyPublicAttributeGroup: #LegacyPublicGroupDefinition | #LegacyPublicGroupExtension
#LegacyMetricGroup: {
	#LegacyGroupIdentity...
	stability:            "stable" | "development" | "release_candidate"
	extends?:             string & !=""
	type:                 "metric"
	annotations?:         #MetricPolicyAnnotations
	deprecated?:          #LegacyStructuredDeprecation
	entity_associations?: [...string & !=""]
	note?:                string
	metric_name:          string & !=""
	instrument:           #Instrument
	unit:                 string & !=""
	attributes:           *[] | [...#LegacyMetricAttributeReference]
}
#MixedAttributeReference: {
	ref:               string & !=""
	requirement_level: #Requirement
	note?:             string
	examples?:         #Examples
}
#MixedSpanAttributeReference: {
	#MixedAttributeReference...
	sampling_relevant?: bool
}

// V1 permits omission at the use site. Do not default here: an inherited
// explicit requirement may still apply. The shared binder resolves defaults.
#LegacyAttributeReference: {
	ref:                string & !=""
	requirement_level?: #Requirement
	brief?:             string & !=""
	note?:              string
	examples?:          #Examples
}
#LegacyMetricAttributeReference: {
	#LegacyAttributeReference...
	annotations?: #AttributeUseAnnotations
}
#LegacySpanAttributeReference: {
	#LegacyAttributeReference...
	sampling_relevant?: bool
	stability?:         #V2SignalStability | null
}
#LegacySpanGroup: {
	#LegacyGroupIdentity...

	// Stock preserves this transitional stability on both V1 spans and V2
	// refinements; do not widen other groups or the authored V2 source lane.
	stability:          "stable" | "development" | "release_candidate"
	extends?:           string & !=""
	type:               "span"
	span_kind:          #SpanKind
	name?:              string
	note?:              string
	requirement_level?: #SignalRequirement
	attributes:         *[] | [...#LegacySpanAttributeReference]
}
#LegacyEventGroup: {
	id:                 string & !=""
	brief:              string & !=""
	stability:          "stable" | "development" | "release_candidate"
	extends?:           string & !=""
	type:               "event"
	name:               string & !=""
	note?:              string
	deprecated?:        #LegacyStructuredDeprecation
	requirement_level?: #SignalRequirement
	attributes:         *[] | [...#LegacyAttributeReference]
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
	#LegacyGroupBase...
	type:        "entity"
	name:        string & !=""
	note?:       string
	deprecated?: #LegacyStructuredDeprecation & {reason: "obsoleted"}
	attributes:  [#LegacyEntityRef, ...#LegacyEntityRef]
}
#LegacyEntityBinding: {
	authored: #LegacyEntityRef
	definitionRoles: [string]: #LegacyAttributeRole
	let key = authored.ref
	let roles = [for k, role in authored if k == "role" {
		role
	}]
	let inherited = [for k, role in definitionRoles if k == key {
		role
	}]
	isIdentifying: list.Concat([roles, inherited, ["descriptive"]])[0] == "identifying"
	// Preserve the earlier fail-closed rule for roleful binding metadata the
	// scoped identity projection does not represent.
	if isIdentifying {
		identityRef: {
			ref: key...
			for k, value in authored if k == "requirement_level" && value != "required" {
				ref: error("unsupported V1 identifying attribute requirement for \(key)")
			}
			if len([for k, _ in authored if k == "note" || k == "examples" {
				k
			}]) > 0 {
				ref: error("unsupported V1 identifying attribute overlay for \(key)")
			}
		}
	}
	projected: {for k, v in authored if k != "role" {
		(k): v...
	}}
}
#LegacyEntityShape: {
	entity: #LegacyEntityGroup
	definitionRoles: [string]: #LegacyAttributeRole
	// Only the exact base ID/name relationship is admitted.
	baseType: entity.name & strings.TrimPrefix(entity.id, "entity.")
	let roleIndex = definitionRoles
	let bindings = [for use in entity.attributes {
		#LegacyEntityBinding

		authored: use...
		definitionRoles: roleIndex...
	}]
	identity: [for binding in bindings if binding.isIdentifying {
		binding.identityRef
	}]
	description: [for binding in bindings if !binding.isIdentifying {
		binding.projected
	}]
}

// Select the shape from decoded discriminants before applying a closed
// payload type. A disjunction of whole groups repeatedly evaluates nested
// enum members and their examples, even though the group tag is known.
#LegacyGroupHeader: {
	type: "attribute_group" | "metric" | "span" | "event" | "entity"
	...
}
#DispatchLegacyGroup: {
	raw:     #LegacyGroupHeader
	checked: raw
	if raw.type == "metric" {checked: __closeAll({#LegacyMetricGroup...})}
	if raw.type == "span" {checked: __closeAll({#LegacySpanGroup...})}
	if raw.type == "event" {checked: __closeAll({#LegacyEventGroup...})}
	if raw.type == "entity" {checked: __closeAll({#LegacyEntityGroup...})}
	if raw.type == "attribute_group" {
		let keys = [for k, _ in raw {
			k
		}]
		let isPublic = list.Contains(keys, "visibility")
		let extends = list.Contains(keys, "extends")
		if isPublic {
			if extends {checked: __closeAll({#LegacyPublicGroupExtension...})}
			if !extends {checked: __closeAll({#LegacyPublicGroupDefinition...})}
		}
		if !isPublic {
			let defs = [for k, v in raw if k == "attributes" for attr in v
			for field, _ in attr if field == "id" {
				field
			}]
			if len(defs) > 0 {checked: __closeAll({#LegacyAttributeGroup...})}
			if len(defs) == 0 {checked: __closeAll({#LegacyPrivateHelper...})}
		}
	}
}
#LegacySourceHeader: {
	file_format?: "definition/1"
	groups:       [#LegacyGroupHeader, ...#LegacyGroupHeader]
}
#DispatchLegacySource: {
	raw: #LegacySourceHeader
	checked: {
		for k, v in raw if k != "groups" {
			(k): v...
		}
		groups: [for group in raw.groups {
			(#DispatchLegacyGroup & {
				raw: group...
			}).checked
		}]
	}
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
		type:               string & !=""
		kind:               #SpanKind
		name:               {note: string & !=""}
		brief:              string & !=""
		note?:              string
		stability:          "stable" | "development"
		requirement_level?: #SignalRequirement
		attributes:         *[] | [...#MixedSpanAttributeReference]
	}]
	events: *[] | [...{
		name:               string & !=""
		brief:              string & !=""
		note?:              string
		stability:          "stable" | "development"
		requirement_level?: #SignalRequirement
		attributes:         *[] | [...#MixedAttributeReference]
	}]
}

// The loader supplies one manifest-free YAML definition per numbered input.
// Keep authored source identity separate from the canonical schema owner.
mixedSources: [string]: [string]: [...{...}]
_mixedInputs: [
	for ordinal in list.SortStrings([for name, _ in mixedSources {
		name
	}])
	for sourcePath, document in mixedSources[ordinal] {
		path:           sourcePath
		document_count: true & (len(document) == 1)
		if len(document) != 1 {
			document_count: error("expected exactly one YAML document in \(sourcePath)")
		}
		definition: document[0]
		versions: [for k, v in document[0] if k == "file_format" {
			v
		}]
		if list.Contains(versions, "definition/2") {
			validated: (definition & #MixedV2Source)...
		}
		if !list.Contains(versions, "definition/2") {
			validated: (#DispatchLegacySource & {
				raw: definition...
			}).checked
		}
	},
]
_mixedRetainsAuthoredSources: *false | true
// This output boundary does not return its temporary authored sidecar.
_mixedDirectoryWireOnlyPublication: *false | true
_mixedLosses:                       {}
_mixedLegacyDisplayNames: [
	for input in _mixedInputs
	for k, groups in input.definition if k == "groups"
	for group in groups for key, _ in group if key == "display_name" {
		group.id
	},
]
if len(_mixedLegacyDisplayNames) > 0 && !_mixedRetainsAuthoredSources {
	_mixedLosses: display_name: error("V1 attribute group display_name is source-only; rerun with --with-sources")
}
_mixedLegacyProseDeprecations: [
	for input in _mixedInputs
	for k, groups in input.definition if k == "groups"
	for group in groups if group.type == "attribute_group"
	for field, attrs in group if field == "attributes"
	for attr in attrs for dep, detail in attr if dep == "deprecated"
	for key, value in detail if key == "reason" && value == "uncategorized"
	for authoredField, _ in detail if authoredField == "renamed_to" {
		attr.id
	},
]
if len(_mixedLegacyProseDeprecations) > 0 && !_mixedRetainsAuthoredSources {
	_mixedLosses: attribute_deprecation: error("V1 uncategorized attribute deprecation renamed_to is source-only; rerun with --with-sources")
}
if len(_mixedLegacyProseDeprecations) > 0 && _mixedDirectoryWireOnlyPublication {
	_mixedLosses: attribute_deprecation_publication: error("V1 directory package cannot publish source-only uncategorized attribute deprecation prose; use import-mixed.sh --with-sources to retain it")
}
_mixedPaths: [for input in _mixedInputs {
	input.path
}] & list.UniqueItems()
_legacyIDs: [
	for input in _mixedInputs
	for field, groups in input.definition if field == "groups"
	for group in groups {
		group.id
	},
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
	for row in _legacyDefinitionRoleRows {
		(row.key): row.value...
	}
}
_legacyAuthoredRolePath: [
	for input in _mixedInputs
	for field, groups in input.definition if field == "groups"
	for group in groups if group.type == "attribute_group" || group.type == "entity"
	for key, attrs in group if key == "attributes"
	for attr in attrs for field, _ in attr if field == "role" {
		input.path
	},
]
if len(_legacyAuthoredRolePath) > 0 && !_mixedRetainsAuthoredSources {
	_mixedLosses: role: error("V1 attribute role is source-only; rerun with --with-sources")
}
_legacyEntityShapes: {
	for input in _mixedInputs
	for field, groups in input.definition if field == "groups"
	for i, group in groups if group.type == "entity" {
		(group.id): (#LegacyEntityShape & {
			entity: input.validated.groups[i]...
			definitionRoles: _legacyDefinitionRoles...
		})...
	}
}
// The qualified V1 conversion is demotion of an obsoleted roleless
// entity. Keep its declaration available for readback; it cannot be
// reconstructed from a public group alone.
_legacyEntityDeprecationChecks: [
	for input in _mixedInputs
	for field, groups in input.definition if field == "groups"
	for group in groups if group.type == "entity"
	for key, _ in group if key == "deprecated" {
		if !_mixedRetainsAuthoredSources || _mixedDirectoryWireOnlyPublication {
			error("V1 entity deprecation demotion requires retained authored sources")
		}
		if len(_legacyEntityShapes[group.id].identity) > 0 {
			error("V1 entity deprecation is supported only for roleless entity demotion: \(group.id)")
		}
	},
]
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
		(rawGroup.id): (input.validated.groups[i] & #LegacyPublicAttributeGroup)...
	}
}
_legacyPrivateHelpers: {
	for input in _mixedInputs
	for field, groups in input.definition if field == "groups"
	for i, group in groups if group.type == "attribute_group" {
		let helper = input.validated.groups[i] & #LegacyPrivateHelper
		if helper != _|_ {
			(helper.id): group...
		}
	}
}
if len(_legacyPrivateHelpers) > 0 && !_mixedRetainsAuthoredSources {
	_mixedLosses: private_helper: error("V1 private helper metadata is source-only; rerun with --with-sources")
}
_legacyTaggedURLHelper: [
	for input in _mixedInputs
	for field, groups in input.definition if field == "groups"
	for helper in groups if helper.id == "url" && helper.type == "attribute_group"
	for field, attrs in helper if field == "attributes"
	for attr in attrs for key, _ in attr if key == "tag" {
		attr.ref
	},
]
if len(_legacyTaggedURLHelper) > 0 {
	if _mixedDirectoryWireOnlyPublication {
		_mixedLosses: private_url_tag_publication: error("V1 directory package cannot publish source-only private URL sensitivity tags; use import-mixed.sh --with-sources to retain them")
	}
	if !_mixedRetainsAuthoredSources {
		_mixedLosses: private_url_tag: error("V1 private URL sensitivity tags require --with-sources")
	}

	// The pinned wire oracle only proves source-only behavior for an unused,
	// standalone V1 helper. Refuse applying these security markers to any
	// consumer until that behavior can be represented and verified.
	_legacyTaggedURLConsumers: [
		for input in _mixedInputs
		for field, groups in input.definition if field == "groups"
		for group in groups for key, parent in group
		if key == "extends" && (parent == "url" || group.id == "url") {
			group.id
		},
	]
	_legacyTaggedURLV2Inputs: [for input in _mixedInputs if list.Contains(input.versions, "definition/2") {
		input.path
	}]
	if len(_legacyTaggedURLConsumers)+len(_legacyTaggedURLV2Inputs) > 0 {
		_mixedLosses: private_url_tag_consumer: error("V1 private URL sensitivity tags are supported only on an unused standalone helper in V1-only input")
	}
}
#LegacyPrivateGroupInclusion: {
	rawParent: string
	if list.Contains([for id, _ in _legacyPrivateHelpers {
		id
	}], rawParent) {
		value: {
			ref_group: rawParent...
		}
	}
	if !list.Contains([for id, _ in _legacyPrivateHelpers {
		id
	}], rawParent) {
		value: error("unresolved V1 private attribute helper \(rawParent)")
	}
}

// Select the ordered path for consumer-local brief overlays as well as
// inheritance. The V2 input grammar remains unchanged.
#LegacyNeedsOrderedSignalEntries: {
	signal: {...}
	value: len([for k, _ in signal if k == "extends" {true}])+
		len([for k, attrs in signal if k == "attributes"
		for attr in attrs for key, _ in attr if key == "brief" {true}]) > 0
}
#LegacyPrivateSignalEntries: {
	signal: {...}
	let attributes = list.Concat([for k, v in signal if k == "attributes" {
		v
	}])
	inlineKeys: [for attr in attributes {
		attr.ref
	}] & list.UniqueItems()
	value: list.Concat([
		[for k, parent in signal if k == "extends" {
			(#LegacyPrivateGroupInclusion & {
				rawParent: parent...
			}).value
		}],
		[for i, key in inlineKeys if key != "" {
			attributes[i]
		}],
	])
}
#LegacyParentGroupInclusion: {
	children:  _
	rawParent: string
	let parent = children[rawParent]
	value: {
		if len([for k, _ in parent if k == "extends" {
			k
		}]) > 0 {
			error("nested legacy public group extension is not supported: \(rawParent)")
		}
		ref_group: strings.TrimPrefix(parent.id, "attribute_group.")
	}
}

// V1 identifies same-kind extends by the exact authored parent group ID.
// The result is a refinement, not another base span or a private helper.
_legacySpans: {
	for input in _mixedInputs
	for field, groups in input.definition if field == "groups"
	for i, group in groups if group.type == "span" {
		(group.id): input.validated.groups[i]...
	}
}
_legacySpanIDs: [for id, _ in _legacySpans {
	id
}]
#LegacyIsSpanRefinement: {
	span: {...}
	parents: [for field, value in span if field == "extends" {
		value
	}]
	value: len([for id in parents if list.Contains(_legacySpanIDs, id) {
		id
	}]) > 0
}
_legacySpanRefinements: {
	for rawID, candidate in _legacySpans if (#LegacyIsSpanRefinement & {
		span: candidate...
	}).value {
		let parent = _legacySpans[candidate.extends]
		(rawID): {
			if (#LegacyIsSpanRefinement & {
				span: parent...
			}).value {
				let grandparent = _legacySpans[parent.extends]
				if (#LegacyIsSpanRefinement & {
					span: grandparent...
				}).value {
					error("nested or cyclic V1 same-kind span extension is not supported beyond two edges: \(rawID)")
				}
			}

			// The V2 base-refinement contract inherits kind, explicit signal
			// requirement, and unpatched metadata. Refuse legacy shapes
			// requiring a different override rather than dropping data.
			if candidate.span_kind != parent.span_kind {
				error("V1 span refinement changes the parent kind: \(rawID)")
			}
			if candidate.requirement_level != _|_ || parent.requirement_level != _|_ {
				error("explicit V1 same-kind span signal requirement is not supported: \(rawID)")
			}

			id:   rawID...
			ref:  strings.TrimPrefix(parent.id, "span.")
			name: {for k, v in candidate if k == "name" {note: v}}
			for k, v in candidate if k == "brief" || k == "stability" || k == "note" {
				(k): v...
			}
			let entries = [for k, attrs in candidate if k == "attributes" for entry in attrs {
				entry
			}]
			let keys = [for entry in entries {
				entry.ref
			}]
			if !list.UniqueItems(keys) {
				error("duplicate V1 span refinement attribute reference: \(rawID)")
			}
			attributes: entries
		}
	}
}

// Share the checked parent projection between normalization and the stage
// witness. Runtime list concatenation alone can hide an inner CUE error.
_legacyParentInclusions: {
	for id, group in _legacyPublicGroups
	for key, parent in group if key == "extends" {
		(id): (#LegacyParentGroupInclusion & {
			children: _legacyPublicGroups...
			rawParent: parent...
		}).value...
	}
}
_normalizedSources: [
	for input in _mixedInputs {
		if list.Contains(input.versions, "definition/2") {
			attributes:       input.validated.attributes...
			attribute_groups: []
			entities:         []
			metrics: input.validated.metrics...
			spans:            input.validated.spans...
			span_refinements: []
			events: input.validated.events...
		}
		if !list.Contains(input.versions, "definition/2") {
			let file = input.validated
			attributes: [
				for group in file.groups if group.type == "attribute_group"
				for attribute in group.attributes for field, id in attribute if field == "id" {
					key: id...
					type: (#NormalizeLegacyAttributeType & {
						input: attribute.type...
					}).value...
					for k, v in attribute if k != "id" && k != "type" && k != "requirement_level" && k != "role" && k != "deprecated" && k != "annotations" {
						(k): v...
					}
					for k, map in attribute if k == "annotations" {
						if len(map) > 0 {
							annotations: map...
						}
					}
					for k, v in attribute if k == "deprecated" {
						deprecated: (#NormalizeLegacyStructuredDeprecation & {
							input: {
								for field, value in v if field != "renamed_to" || v.reason == "renamed" {
									(field): value...
								}
							}
						}).value...
					}
				},
			]
			attribute_groups: list.Concat([[
				for i, rawGroup in input.definition.groups for flag, visibility in rawGroup if flag == "visibility" && visibility == "public" {
					let group = file.groups[i] & #LegacyPublicAttributeGroup
					id:         strings.TrimPrefix(group.id, "attribute_group.")
					visibility: "public"
					for k, v in group if k == "brief" || k == "stability" || k == "note" {
						(k): v...
					}
					attributes: list.Concat([
						[for k, _ in group if k == "extends" {
							_legacyParentInclusions[group.id]
						}],
						[for attribute in group.attributes {
							for k, id in attribute if k == "id" {
								ref: id...
								requirement_level: attribute.requirement_level...
							}
							for k, _ in attribute if k == "ref" {
								attribute
							}
						}],
					])
				},
			], [
				for group in file.groups if group.type == "attribute_group"
				if list.Contains([for id, _ in _legacyPrivateHelpers {
					id
				}], group.id) {
					let helper = _legacyPrivateHelpers[group.id]
					id:         helper.id
					visibility: "internal"
					attributes: [
						for item in (#LegacyPrivateSignalEntries & {
							signal: helper...
						}).value {
							for field, val in item if field != "sampling_relevant" && field != "annotations" && field != "tag" {
								(field): val...
							}
						},
					]
				},
			], [
				for entity in file.groups if entity.type == "entity"
				let shape = _legacyEntityShapes[entity.id]
				if len(shape.identity) == 0 && shape.baseType != "" {
					// Stock preserves the raw ID, not the entity name.
					// import-v2's list uniqueness rejects normalized
					// public-group collisions before any output.
					//
					id:         entity.id...
					visibility: "public"
					for k, v in entity if k == "brief" || k == "note" || k == "stability" {
						(k): v...
					}
					for k, v in entity if k == "deprecated" {
						deprecated: (#NormalizeLegacyStructuredDeprecation & {
							input: v...
						}).value...
					}

					attributes: shape.description...
				},
			]])
			entities: [
				for entity in file.groups if entity.type == "entity"
				let shape = _legacyEntityShapes[entity.id]
				if len(shape.identity) > 0 {
					type: shape.baseType...
					for k, v in entity if k == "brief" || k == "note" || k == "stability" {
						(k): v...
					}

					identity: shape.identity...
					description: shape.description...
				},
			]
			metrics: [
				for group in file.groups if group.type == "metric" {
					name: group.metric_name...
					for k, v in group if k != "id" && k != "type" && k != "metric_name" && k != "extends" && k != "attributes" && k != "deprecated" {
						(k): v...
					}
					for k, v in group if k == "deprecated" {
						deprecated: (#NormalizeLegacyStructuredDeprecation & {
							input: v...
						}).value...
					}
					if group.extends != _|_ {
						attributes: (#LegacyPrivateSignalEntries & {
							signal: group...
						}).value...
					}
					if group.extends == _|_ {
						attributes: group.attributes...
					}
				},
			]
			spans: [
				for i, group in file.groups if group.type == "span"
				if !(#LegacyIsSpanRefinement & {
					span: group...
				}).value {
					// Strip only the leading legacy namespace. A string V1
					// name documents naming; braces there are not templates.
					type: strings.TrimPrefix(group.id, "span.")
					kind: group.span_kind...
					name: {for k, v in group if k == "name" {
						note: v...
					}}
					for k, v in group if k != "id" && k != "type" && k != "span_kind" && k != "name" && k != "extends" && k != "attributes" {
						(k): v...
					}
					if !(#LegacyNeedsOrderedSignalEntries & {
						signal: input.definition.groups[i]...
					}).value {
						attributes: [for item in group.attributes {
							for field, value in item if field != "stability" {
								(field): value...
							}
						}]
					}
				},
			]
			span_refinements: [
				for group in file.groups if group.type == "span"
				if (#LegacyIsSpanRefinement & {
					span: group...
				}).value {
					_legacySpanRefinements[group.id]
				},
			]
			events: [
				for i, group in file.groups if group.type == "event" {
					// Event identity is the authored name, never the group ID.
					for k, v in group if k != "id" && k != "type" && k != "extends" && k != "attributes" && k != "deprecated" {
						(k): v...
					}
					for k, v in group if k == "deprecated" {
						deprecated: (#NormalizeLegacyStructuredDeprecation & {
							input: v...
						}).value...
					}
					if !(#LegacyNeedsOrderedSignalEntries & {
						signal: input.definition.groups[i]...
					}).value {
						attributes: group.attributes...
					}
				},
			]
		}
	},
]

// Accumulate declarations before projecting to dictionaries. A per-file
// projection would silently coalesce identical declarations across files.
_normalizedDefinition: {
	file_format: "definition/2"
	for field in ["attributes", "attribute_groups", "entities", "metrics", "spans", "span_refinements", "events"] {
		(field): list.Concat([for entry in _normalizedSources {
			entry[field]
		}])
	}
}

#LegacyAuthoredBindingAnnotations: {
	authored: {...}
	value: {
		for field, bindings in authored if field == "attributes"
		for binding in bindings
		for k, annotations in binding if k == "annotations" {
			(binding.ref): annotations...
		}
	}
}
_legacyHelperAnnotationMaps: {
	for id, helper in _legacyPrivateHelpers {
		let maps = (#LegacyAuthoredBindingAnnotations & {
			authored: helper...
		}).value
		if len(maps) > 0 {
			(id): maps...
		}
	}
}
_legacyHelperAnnotationIDs: [for id, _ in _legacyHelperAnnotationMaps {
	id
}]
// Validate unsupported consumers explicitly, even if their result would be
// omitted from publication. V1 replacement is not V2 group annotation merge.
_legacyAnnotationChecks: [
	for groupID, _ in _legacyHelperAnnotationMaps {
		if _legacyPrivateHelpers[groupID].extends != _|_ {
			error("nested V1 private helper annotation replacement is not supported: \(groupID)")
		}
	},
	for input in _mixedInputs
	for field, groups in input.definition if field == "groups"
	for group in groups
	for k, parent in group if k == "extends" {
		if group.type != "metric" && list.Contains(_legacyHelperAnnotationIDs, parent) {
			error("V1 private helper annotations are supported only by a direct metric child: \(group.id)")
		}
		if group.type == "metric" && !list.Contains(_legacyHelperAnnotationIDs, parent) {
			let local = (#LegacyAuthoredBindingAnnotations & {
				authored: group...
			}).value
			if len(local) > 0 {
				error("V1 metric annotation replacement with extends requires an annotated private helper")
			}
		}
	},
]
_legacyMetricAnnotationMaps: {
	for input in _mixedInputs
	for field, groups in input.definition if field == "groups"
	for group in groups if group.type == "metric" {
		let local = (#LegacyAuthoredBindingAnnotations & {
			authored: group...
		}).value
		let inherited = {
			for k, parent in group if k == "extends" && list.Contains(_legacyHelperAnnotationIDs, parent) {
				_legacyHelperAnnotationMaps[parent]
			}
		}

		// Merge the inherited and local key sets before restoring any closure
		// carried by the spread map. Local annotations win on matching keys.
		let effective = __reclose({
			for key, annotations in inherited if local[key] == _|_ {
				(key): annotations...
			}

			local...
		})
		if len(effective) > 0 {
			(group.metric_name): effective...
		}
	}
}

// The mixed V1 ingress carries ordered inherited bindings into the shared
// resolver. The ordinary V2 source grammar is not widened by this adapter.
_legacySpanBindingStability: [
	for input in _mixedInputs
	for field, groups in input.definition if field == "groups"
	for i, group in groups if group.type == "span"
	for k, attrs in group if k == "attributes"
	for attr in attrs for key, v in attr if key == "stability" {
		span:      strings.TrimPrefix(input.validated.groups[i].id, "span.")
		attribute: attr.ref
		value:     v
		refinement: (#LegacyIsSpanRefinement & {
			span: group...
		}).value
	},
]
if len(_legacySpanBindingStability) > 0 {
	if !_mixedRetainsAuthoredSources || _mixedDirectoryWireOnlyPublication {
		_mixedLosses: span_binding_stability: error("V1 span use-site stability presence requires retained authored sources")
	}
	for binding in _legacySpanBindingStability if binding.refinement {
		_mixedLosses: span_binding_refinement_stability: error("V1 span refinement use-site stability is outside the qualified source lane")
	}
}

// Keep clear intent alongside the exact local authored ref. The shared
// group resolver carries it with the winning note, not the consumer ID.
_legacyHelperNoteClears: {
	for id, helper in _legacyPrivateHelpers {
		let clear = {
			for field, attrs in helper if field == "attributes"
			for attr in attrs for key, value in attr if key == "note" && value == "" {(attr.ref): true}
		}
		if len(clear) > 0 {(id): clear}
	}
}
// Check only authored helper IDs/edges before expanding bindings. Otherwise
// a too-deep graph can exhaust the shared evaluator before its normal
// depth/cycle diagnostic. The existing limit includes the consumer's edge.
_legacyPrivateParents: {
	for id, helper in _legacyPrivateHelpers
	for key, target in helper if key == "extends" {
		(id): target...
	}
}
_legacyPrivateParentIDs: [for id, _ in _legacyPrivateParents {
	id
}]
_legacyNoteClearOwnerIDs: [for id, _ in _legacyHelperNoteClears {
	id
}]
_legacyNoteClearPaths: {
	"0": [for id, _ in _legacyPrivateHelpers {{last: id, path: [id]}}]
	for depth in list.Range(1, 8, 1) {
		("\(depth)"): [
			for node in _legacyNoteClearPaths["\(depth-1)"]
			if list.Contains(_legacyPrivateParentIDs, node.last) {
				last: _legacyPrivateParents[node.last]
				path: list.Concat([node.path, [last]])
			},
		]
	}
}
_legacyHelperNoteClearChecks: [
	for id, _ in _legacyHelperNoteClears {
		if !_mixedRetainsAuthoredSources || _mixedDirectoryWireOnlyPublication {
			error("V1 private helper note clears require retained authored sources: \(id)")
		}
		if _legacyHelperAnnotationMaps[id] != _|_ {
			error("V1 private helper note clears cannot combine annotation replacement: \(id)")
		}
	},
	if len(_legacyNoteClearOwnerIDs) > 0 {
		for node in _legacyNoteClearPaths["7"]
		if len([for id in node.path if list.Contains(_legacyNoteClearOwnerIDs, id) {
			id
		}]) > 0 {
			error("V1 attribute group cycle or more than seven inclusion edges in authored note-clear lineage: \(strings.Join(node.path, " -> "))")
		}
	},
]
_legacyMetricNoteClears: {
	for input in _mixedInputs
	for field, groups in input.definition if field == "groups"
	for metric in groups if metric.type == "metric" {
		let clear = {
			for field, attrs in metric if field == "attributes"
			for attr in attrs for key, value in attr if key == "note" && value == "" {(attr.ref): true}
		}
		if len(clear) > 0 {(metric.metric_name): clear}
	}
}
_legacyMetricNoteClearChecks: [
	for metric, _ in _legacyMetricNoteClears {
		if !_mixedRetainsAuthoredSources || _mixedDirectoryWireOnlyPublication {
			error("V1 direct metric note clears require retained authored sources: \(metric)")
		}
		if _legacyMetricAnnotationMaps[metric] != _|_ {
			error("V1 direct metric note clears cannot combine annotation replacement: \(metric)")
		}
	},
]
_legacyRegistryOverlays: {
	for owner, keys in _legacyHelperNoteClears {
		legacy_authored_note_clears: helper: {
			(owner): keys...
		}
	}
	for owner, keys in _legacyMetricNoteClears {
		legacy_authored_note_clears: metric: {
			(owner): keys...
		}
	}

	for binding in _legacySpanBindingStability if binding.value != null && !binding.refinement {
		spans: (binding.span): legacy_binding_stability: {
			(binding.attribute): binding.value...
		}
	}

	for groupID, helper in _legacyPrivateHelpers {
		attribute_groups: (groupID): retain_legacy_catalog: true
		let tags = {
			for _, attrs in {for k, v in helper if k == "attributes" {
				(k): v...
			}}
			for entry in attrs
			for field, flag in entry if field == "sampling_relevant" {
				(entry.ref): flag...
			}
		}
		if len(tags) > 0 {legacy_helper_sampling: (groupID): tags}
	}

	for helperID, annotations in _legacyHelperAnnotationMaps {
		legacy_helper_replace_attribute_annotations: {
			(helperID): annotations...
		}
	}
	for name, annotations in _legacyMetricAnnotationMaps {
		metrics: (name): {
			legacy_replace_attribute_annotations: annotations...
		}
	}

	// Unlike a V2 authoring refinement, an absent note in the V1 child
	// must not copy the parent's authored note into the wire refinement.
	for rawID, span in _legacySpanRefinements {
		let authoredParent = _legacySpans[_legacySpans[rawID].extends]
		span_refinements: (span.id): {
			if span.note == _|_ {legacy_omit_parent_note: true}
			legacy_same_kind_parent: {
				if (#LegacyIsSpanRefinement & {
					span: authoredParent...
				}).value {"refinement"}
				if !(#LegacyIsSpanRefinement & {
					span: authoredParent...
				}).value {"base"}
			}
		}
	}
	for input in _mixedInputs
	for field, groups in input.definition if field == "groups"
	for i, original in groups if original.type == "span" || original.type == "event"
	if !(#LegacyIsSpanRefinement & {
		span: original...
	}).value || original.type != "span"
	if (#LegacyNeedsOrderedSignalEntries & {
		signal: original...
	}).value {
		let originalSignal = input.validated.groups[i]
		let entries = (#LegacyPrivateSignalEntries & {
			signal: original...
		}).value
		if original.type == "span" {
			spans: (strings.TrimPrefix(originalSignal.id, "span.")): attribute_entries: [for item in entries {
				for field, value in item if field != "stability" {
					(field): value...
				}
			}]
		}
		if original.type == "event" {
			events: (originalSignal.name): {
				attribute_entries: entries...
			}
		}
	}
}

// The presence of a V1 authored body is an explicit target-format boundary,
// independent of whether that body matches a supported preview shape. Check
// raw decoded discriminants before the full canonical evaluator can emit
// incidental errors from closed bodyless event or inherited helper types.
_v1BodyPreflightInputs: [
	for ordinal in list.SortStrings([for name, _ in mixedSources {
		name
	}])
	for sourcePath, documents in mixedSources[ordinal] {
		path:  sourcePath
		count: true
		if len(documents) != 1 {count: error("expected exactly one YAML document in \(sourcePath)")}
		authored: documents[0]
		versions: [for key, value in authored if key == "file_format" {
			value
		}]
	},
]
_v1BodyProjectionBoundaries: [
	for input in _v1BodyPreflightInputs
	if len(input.versions) == 0 || list.Contains(input.versions, "definition/1")
	for field, groups in input.authored if field == "groups"
	if (groups & [...]) != _|_
	for i, group in groups if (group & {...}) != _|_
	for key, value in group if key == "type" && value == "event"
	for key, body in group if key == "body" {
		path:    input.path
		pointer: "/groups/\(i)/body"
		value:   body
	},
]

// Re-use the existing typed source dispatch on an ephemeral structural
// witness. Bodies are typed separately from their headers. Neither this
// bodyless witness nor its typed bodies can feed canonical normalization.
_v1BodyPreflightStructure: [
	for input in _v1BodyPreflightInputs {
		single_document: input.count
		if list.Contains(input.versions, "definition/2") {
			document: (input.authored & #MixedV2Source)...
		}
		if !list.Contains(input.versions, "definition/2") {
			let structural = {
				for key, value in input.authored if key != "groups" {
					(key): value...
				}
				groups: [
					for group in input.authored.groups {
						let event = list.Contains([for k, v in group if k == "type" {
							v
						}], "event")
						for k, v in group if !event || k != "body" {
							(k): v...
						}
					},
				]
			}

			document: (#DispatchLegacySource & {
				raw: structural...
			}).checked
		}
	},
]
_v1BodyPreflightTyped: [
	for boundary in _v1BodyProjectionBoundaries {
		path:    boundary.path
		pointer: boundary.pointer
		body:    boundary.value & (#V1AuthoredEventBodyTree & {depth: 1}).value
	},
]

// The shell serializes this barrier before invoking the canonical resolver.
// Include validation in the private intermediate to force every document,
// even those fields which the normalized projection does not read.
mixedStage: _
if len(_v1BodyProjectionBoundaries) > 0 {
	mixedStage: {
		// Force structural errors to remain visible when a document is
		// malformed; only a valid witness can classify projection loss.
		preflight: {
			sources: _v1BodyPreflightStructure...
			bodies: _v1BodyPreflightTyped...
		}
		if len(json.Marshal(preflight)) > 0 {
			let first = _v1BodyProjectionBoundaries[0]
			refusal: error("legacy_event_body_unrepresentable_v2: V1 event body is not representable in resolved/2.0 at \(first.path) \(first.pointer); publication refused. Inspect the authored source or use the explicit V1 body preview when supported.")
		}
	}
}
if len(_v1BodyProjectionBoundaries) == 0 {
	mixedStage: _bodylessMixedStage...
}

_bodylessMixedStage: {
	source:   _normalizedDefinition
	overlays: _legacyRegistryOverlays
	validation: {
		paths:                     _mixedPaths
		group_ids:                 _legacyIDs
		public_parent_checks:      _legacyParentInclusions
		span_parent_checks:        _legacySpanRefinements
		annotation_checks:         _legacyAnnotationChecks
		entity_deprecation_checks: _legacyEntityDeprecationChecks
		note_clear_checks:         _legacyHelperNoteClearChecks
		metric_note_clear_checks:  _legacyMetricNoteClearChecks
		document_counts: [for input in _mixedInputs {
			input.document_count
		}]
		documents: [for input in _mixedInputs {
			input.validated
		}]
		losses: _mixedLosses
	}
	if len(_legacyDemotions) > 0 {mixedImportDiagnostics: _legacyDemotions}
	if _mixedRetainsAuthoredSources {
		mixedInputSources: [for input in _mixedInputs {
			path:       input.path
			definition: input.definition
		}]
	}
}
