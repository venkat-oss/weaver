@version(v0.18.0)

// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"encoding/json"
	"list"
	"regexp"
	"strconv"
	"strings"
	"struct"
)

// Keep the resolved wire shape, including object-versus-string and an
// explicitly empty rationale. Definitions close each arm independently.
#ConditionalRequirement: close({conditionally_required: string, recommended?: _|_, opt_in?: _|_})
#ExplainedRecommendation: close({recommended: string, conditionally_required?: _|_, opt_in?: _|_})
#ExplainedOptIn: close({opt_in: string, conditionally_required?: _|_, recommended?: _|_})
#OptInRequirement:        "opt_in" | #ExplainedOptIn
#Requirement:             "required" | "recommended" | #OptInRequirement | #ConditionalRequirement | #ExplainedRecommendation | error("requirement_level: expected one valid binding requirement")

#ScalarType:             "string" | "int" | "boolean" | "double"
#ArrayType:              "string[]" | "int[]" | "boolean[]" | "double[]"
#PrimitiveAttributeType: #ScalarType | #ArrayType | "any"
#TemplateAttributeType: "template[string]" | "template[int]" | "template[boolean]" | "template[double]" |
	"template[string[]]" | "template[int[]]" | "template[boolean[]]" | "template[double[]]" | "template[any]"
#NamedAttributeType: #PrimitiveAttributeType | #TemplateAttributeType
#Int64:              int & >=-9223372036854775808 & <=9223372036854775807
#FiniteDouble:       number & >=-1.7976931348623157e308 & <=1.7976931348623157e308
#ExampleAtom:        string | bool | #FiniteDouble

// References defer the element constraint until binding selects the attribute.
#Examples: #ExampleAtom | [...#ExampleAtom] | [...[...#ExampleAtom]]

#ExamplesByType: {
	string:      string | [...string]
	int:         #Int64 | [...#Int64]
	boolean:     bool | [...bool]
	double:      #FiniteDouble | [...#FiniteDouble]
	"string[]":  [...string] | [...[...string]]
	"int[]":     [...#Int64] | [...[...#Int64]]
	"boolean[]": [...bool] | [...[...bool]]
	"double[]":  [...#FiniteDouble] | [...[...#FiniteDouble]]
}

#ExactScalarValue: string | bool | #Int64 | (float & #FiniteDouble)

// These registry examples are not recursive OTLP AnyValues. Mixed int/float
// numeric-only lists are decoded by stock as all doubles. Templates carry
// their parameter type in the tag; assignment strings are opaque examples.
#WireExample: #ExactScalarValue | [...string] | [...bool] | [...#Int64] | [...(float & #FiniteDouble)] |
	[...[...string]] | [...[...bool]] | [...[...#Int64]] | [...[...(float & #FiniteDouble)]] |
	([...#ExactScalarValue] & list.MatchN(>=1, string | bool))

// Match the resolved v2 default note for renames before comparing metadata.
#V2Deprecation: {
	reason:     "renamed"
	renamed_to: string
	note:       *"Replaced by `\(renamed_to)`." | string
} | {
	reason: "obsoleted" | "uncategorized"
	note:   string
}

// V1 authored bodies are source-only: these types are shared by preview and
// projection-loss preflight, never part of #ResolvedRegistry or wire output.
#V1AuthoredEventBodyMetadata: {
	id:                string & !=""
	brief?:            string
	note?:             string
	stability?:        #EventStability
	requirement_level: #Requirement
}

// Bounded source grammar. "undefined" is a V1 spelling, not a coercion
// to any or a V2 output. Its only admitted examples are authored strings.
#V1AuthoredEventBodyLeaf: {
	#V1AuthoredEventBodyMetadata...
	type!: "enum" | "string" | "double" | "int" | "undefined"
	if type == "enum" {
		members: [#V1AuthoredEventBodyEnumMember, ...#V1AuthoredEventBodyEnumMember]
		examples?: (#TypedAttributeExamples & {kind: "string"}).value...
		if !list.UniqueItems([for member in members {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			member.id...
		}]) {
			error("duplicate V1 event body enum member ID")
		}
	}
	if type == "string" || type == "double" || type == "int" {
		examples?: (#TypedAttributeExamples & {
			kind: type...
		}).value...
	}
	if type == "undefined" {examples?: [string, ...string]}
}

// Parameterized by depth, not event name; both shapes share the checked
// metadata and leaf domain. No deeper containers have a source contract.
#V1AuthoredEventBodyTree: {
	depth: int & >=1 & <=4
	value: #V1AuthoredEventBodyLeaf | __closeAll({
		#V1AuthoredEventBodyMetadata...
		type!: "map" | "map[]"
		if depth >= 4 {error("V1 event body exceeds four levels")}
		if depth < 4 {
			let NextDepth = depth + 1
			let child = (#V1AuthoredEventBodyTree & {depth: NextDepth}).value
			fields: [child, ...child]
			if !list.UniqueItems([for field in fields {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				field.id...
			}]) {
				error("duplicate V1 event body field ID")
			}
		}
	})
}
#V1AuthoredEventBodyEnumMember: {
	#EnumMember...
	value:        string
	annotations?: _|_
	deprecated?:  _|_
}

// Code-generation exclusion changes a generator's view, not dependency
// visibility or the contents of a published registry. Preserve authored false.
#CodeGenerationExclusion: {
	exclude?: bool
}

// Enum value domains are open: examples need not name a member.
#EnumValue: #ExactScalarValue
#EnumMember: {
	annotations?: {
		code_generation?:     #CodeGenerationExclusion
		privacy_sensitivity?: string
	}
	id:          string & !=""
	value?:      #EnumValue
	stability:   #V2SignalStability
	brief?:      string
	note?:       string
	deprecated?: #V2Deprecation
}
#EnumMembers:      [...#EnumMember]
#AuthoredEnumType: {members: #EnumMembers}
#EnumType: {
	members: #EnumMembers
	_memberIDs: [for member in members {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		member.id...
	}] & list.UniqueItems()
}
#AttributeType: #NamedAttributeType | #EnumType

#TypedAttributeExamples: {
	kind:  #ScalarType | #ArrayType
	value: #ExamplesByType[kind]
} | {
	kind:  "any" | #TemplateAttributeType
	value: #WireExample
} | {
	kind:  #EnumType
	value: #EnumValue | [...#EnumValue]
}
#ConcreteAttributeType: #NamedAttributeType | __closeAll({
	#EnumType...
	members: [...__closeAll({#EnumMember..., value: #EnumValue})]
})
#ResolveAttributeType: {
	input: #NamedAttributeType
	value: input
} | {
	input: #EnumType
	value: #ConcreteAttributeType & {
		members: [for member in input.members {
			id:    member.id...
			value: (*(member.id) | #EnumValue)...
			stability: member.stability...
			for field, val in member if field != "id" && field != "stability" {
				(field): val...
			}
		}]
	}
}

#AttributeAnnotations: {
	#DependencyExclusion...
	code_generation?:     #CodeGenerationExclusion
	value?:               {unbounded_size?: bool}
	enum_fallback?:       string & !=""
	privacy_sensitivity?: string
}

// Use-site annotations cannot change which owner definitions are exported.
#AttributeUseAnnotations: {
	code_generation?: #CodeGenerationExclusion
	value?:           {unbounded_size?: bool}
}

// The typed annotation namespaces have scalar leaves. Take the last authored
// leaf, not the last namespace, so {} is inheritance, not deletion. The
// Scalar privacy tags and enum fallbacks remain definition-owned. The
// normal map merge must not try to iterate the fields of a scalar string.
#MergeAttributeUseAnnotations: {
	layers: [...#AttributeAnnotations]
	value: #AttributeAnnotations & {
		for ns, _ in {for layer in layers for name, _ in layer if !list.Contains(["privacy_sensitivity", "enum_fallback"], name) {(name): true}} {
			(ns): {
				let values = [for layer in layers for name, body in layer if name == ns {
					// TODO(cue-fix): under the old semantics the embedding below closed the
					// enclosing struct when the comprehension fired; it no longer does.
					body...
				}]
				for leaf, _ in {for body in values for key, _ in body {(key): true}} {
					let candidates = [for body in values for key, v in body if key == leaf {
						// TODO(cue-fix): under the old semantics the embedding below closed the
						// enclosing struct when the comprehension fired; it no longer does.
						v...
					}]

					(leaf): candidates[len(candidates)-1]...
				}
			}
		}
		for layer in layers for key, memberID in layer if key == "enum_fallback" {
			enum_fallback: memberID...
		}
		for layer in layers for key, tag in layer if key == "privacy_sensitivity" {
			privacy_sensitivity: tag...
		}
	}
}

#AttributeFields: {
	annotations?: #AttributeAnnotations
	type:         #AttributeType
	brief:        string & !=""
	note?:        string
	examples?:    (#TypedAttributeExamples & {kind: type}).value
}

#Attribute: {
	#AttributeFields...
	stability: #V2SignalStability
}

#LocalAttribute: {
	#Attribute...
	deprecated?: #V2Deprecation
}

#ResolvedAttributeDefinition: {
	#LocalAttribute...
	type: #ConcreteAttributeType
}
#NormalizeAttribute: {
	input: #LocalAttribute
	let source = input
	value: #ResolvedAttributeDefinition & {
		type: (#ResolveAttributeType & {input: source.type}).value
		for field, item in source if field != "type" {
			(field): item...
		}
	}
}

#Reference: {
	annotations?:      #AttributeUseAnnotations
	requirement_level: #Requirement
	brief?:            string & !=""
	note?:             string
	examples?:         #Examples
}

#Instrument:        "counter" | "updowncounter" | "gauge" | "histogram"
#SignalRequirement: "recommended" | "opt_in"
#SchemaURL:         string & =~"^https?://[^/?#[:space:]]+/([^/?#[:space:]]+/)*[0-9]+\\.[0-9]+\\.[0-9]+$"

// Association expressions preserve branch order. Local names bind first;
// only an explicitly pinned direct provider may supply a missing name.
#Association:  (string & !="") | {one_of: [#Association, ...#Association], all_of?: _|_} | {all_of: [#Association, ...#Association], one_of?: _|_}
#Associations: [...#Association]

_declaredEntityTypes: [for entityType, _ in registry.entities {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	entityType...
}]
_entityRefinementIDs: [
	for raw, _ in registry.entity_refinements {strings.TrimPrefix(raw, "entity.")},
] & list.UniqueItems()
_localEntityAssociationIDs: list.Concat([_declaredEntityTypes, _entityRefinementIDs])
#ResolveAssociation: {
	input: #Association
	value: {
		if (input & string) != _|_ {
			type: (input & string)...
			if !list.Contains(_localEntityAssociationIDs, type) {
				let matches = [for provider in _associationProviders for id, _ in provider.entities if id == type {
					// TODO(cue-fix): under the old semantics the embedding below closed the
					// enclosing struct when the comprehension fired; it no longer does.
					provider.schema_url...
				}]
				if len(matches) != 1 {
					_exists: error("unresolved entity association \(type)")
				}
				if len(matches) == 1 {
					provenance: {
						source: matches[0]...
					}
				}
			}
		}
		if (input & {...}) != _|_ {
			for op, items in (input & {...}) {
				(op): [for child in items {
					// TODO(cue-fix): under the old semantics the embedding below closed the
					// enclosing struct when the comprehension fired; it no longer does.
					(#ResolveAssociation & {
						input: child...
					}).value...
				}]
			}
		}
	}
}

#HasAssociations: {
	entity_associations?: #Associations
}

#ResolveAssociations: {
	input: #Associations
	value: [for assoc in input {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		(#ResolveAssociation & {
			input: assoc...
		}).value...
	}]
}

#GroupRef: {ref?: _|_, unref?: _|_, ref_group: string & !=""}
#GroupAttributeRef: {
	unref?: _|_
	ref_group?: _|_
	annotations?:       #AttributeUseAnnotations
	ref:                string & !=""
	requirement_level?: #Requirement
	brief?:             string & !=""
	note?:              string
	examples?:          #Examples
}

// A published group provides a definition for a new slot and a separate
// requirement patch for an inherited slot.
#SpanGroupAttributeRef: {
	#GroupAttributeRef...
	sampling_relevant?: bool
}
#SpanGroupEntries: [...(#GroupRef | #SpanGroupAttributeRef)]
#ExpandedGroupAttribute: {
	#SpanGroupAttributeRef...
	provider_base?: #ResolvedAttributeUse
	// Internal state of the selected authored note layer. A source V1
	// clear carries its owner through helper inheritance; it is never wire.
	// #ExpandEntries checks concrete authored note presence before tagging.
	legacy_note_clear?: {owner: string & !=""}
}
#AuthoredNoteClearOwners: [string & !=""]: [string & !=""]: true
#GroupDependency: {
	schema_url: #SchemaURL
	group:      string & !=""
}
#GroupProvider: {
	#GroupDependency...
	member_schema_url?: #SchemaURL
	attributes: [string & !=""]: __closeAll({
		#ResolvedAttributeUse...
		provenance: source: #SchemaURL
	})
}

#GroupEntries:        [...(#GroupRef | #GroupAttributeRef)]
#DependencyExclusion: {dependency_resolution?: {exclude: bool}}

// Share public semantics without sharing the canonical adapter markers or
// the normal/required presence of the visibility discriminator.
#AttributeGroupEntries: {
	attributes: *[] | #GroupEntries
}
#PublicAttributeGroupMetadata: {
	brief:        string & !=""
	stability:    #V2SignalStability
	note?:        string
	deprecated?:  #V2Deprecation
	annotations?: #DependencyExclusion
}
#PublicAttributeGroupFields: {
	#AttributeGroupEntries...
	#PublicAttributeGroupMetadata...
}
#AttributeGroup: __closeAll({
	#AttributeGroupEntries...
	visibility: "internal"
	// V1 packages retain catalog variants from private inheritance helpers
	// even when no public signal binds that intermediate projection.
	retain_legacy_catalog?: true
}) | __closeAll({
	#PublicAttributeGroupFields...
	visibility: "public"
})

#Metric: {
	// Internal V1 ingress evidence keyed by the direct annotated attribute.
	legacy_replace_attribute_annotations?: [string & !=""]: #AttributeUseAnnotations
	attribute_entries?: #GroupEntries
	annotations?:       #MetricPolicyAnnotations
	deprecated?:        #V2Deprecation
	#HasAssociations...
	instrument:         #Instrument
	unit:               string & !=""
	stability:          #V2SignalStability
	brief:              string & !=""
	note?:              string
	requirement_level?: #SignalRequirement
	attributes: [string]: #Reference
	if attribute_entries != _|_ {attributes: close({})}
}

#AttributeRemoval: {ref?: _|_, ref_group?: _|_, unref: string & !=""}
#MetricRefinementEntries: [...(#GroupRef | #GroupAttributeRef | #AttributeRemoval)]
#SpanRefinementEntries:   [...(#GroupRef | #SpanGroupAttributeRef | #AttributeRemoval)]
#MetricRefinement: {
	ref:        string & !=""
	attributes: *[] | #MetricRefinementEntries
	#HasAssociations...
	brief?:       string & !=""
	note?:        string
	stability?:   #V2SignalStability
	deprecated?:  #V2Deprecation
	annotations?: #MetricPolicyAnnotations
}

#SpanKind: "internal" | "client" | "server" | "producer" | "consumer"

#SpanReference: {
	#Reference...
	sampling_relevant?: bool
}

#SpanPolicyAnnotations: {
	code_generation?: #CodeGenerationExclusion
	compatibility?:   {policy_exceptions: [...string]}
	stability?:       {policy_exceptions: [...string]}
}

#V2SpanRefinement: {
	brief?:     string
	note?:      string
	stability?: #V2SignalStability
	// Renamed-to refinement targets require their own kind-aware resolver.
	deprecated?:  #V2Deprecation & {reason: "obsoleted" | "uncategorized"}
	ref:          string & !=""
	name?:        #SpanName
	attributes?:  #SpanRefinementEntries
	annotations?: #SpanPolicyAnnotations
}

// Internal adapter input, not part of the V2 authored source grammar.
#SpanRefinement: {
	#V2SpanRefinement...
	legacy_omit_parent_note?: true
	legacy_same_kind_parent?: "base" | "refinement"
	if legacy_omit_parent_note != _|_ {note?: _|_}
}

// Keep authored patterns distinct from the parsed name that consumers see.
#SpanName: {
	note?:      string
	templates?: [...#SpanTemplateInput]
}
#SpanTemplatePart: {type: "literal", value: string & !=""} |
	{type: "attribute", attribute: string & !=""}
#SpanTemplateInput: string | {
	pattern:     string
	attributes?: [...string]
	parts?:      [...#SpanTemplatePart]
}
#ParsedSpanTemplate: {
	pattern:    string
	attributes: [...string]
	parts:      [...#SpanTemplatePart]
}
#ResolvedSpanName: {
	note?:      string
	templates?: [#ParsedSpanTemplate, ...#ParsedSpanTemplate]
}
#ParseSpanTemplate: {
	input: #SpanTemplateInput
	let candidate = {
		if (input & string) != _|_ {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			(input & string)...
		}
		if (input & string) == _|_ {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			input.pattern...
		}
	}
	let matches = regexp.FindAllSubmatch(#"([^{}]+)|\{([A-Za-z0-9._]+)\}"#, candidate, -1)
	let keys = [for part in matches if part[2] != "" {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		part[2]...
	}]
	value: #ParsedSpanTemplate & {
		if strings.TrimSpace(candidate) == "" || strings.Join([for part in matches {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			part[0]...
		}], "") != candidate {
			error("invalid span name template \(candidate)")
		}
		pattern: candidate
		attributes: [for i, key in keys if !list.Contains(list.Take(keys, i), key) {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			key...
		}]
		parts: [
			for part in matches {
				if part[1] != "" {type: "literal", value: part[1]}
				if part[2] != "" {type: "attribute", attribute: part[2]}
			},
		]
		if (input & string) == _|_ {
			for k, v in input if k == "parts" || k == "attributes" {
				(k): v...
			}
		}
	}
}
#ResolveSpanName: {
	authored: #SpanName
	value: #ResolvedSpanName & {
		for k, v in authored if k == "note" {
			(k): v...
		}
		for k, patterns in authored if k == "templates" && len(patterns) > 0 {
			templates: [for patternInput in patterns {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				(#ParseSpanTemplate & {
					input: patternInput...
				}).value...
			}]
		}
	}
}
#SpanNameBindings: {
	name:     #ResolvedSpanName
	bindings: {...}
	consumer: string
	value: name & {
		let keys = [for key, _ in bindings {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			key...
		}]
		for k, templates in name if k == "templates"
		for template in templates for key in template.attributes if !list.Contains(keys, key) {
			error("span \(consumer) name references attribute \(key) which is not bound on the span")
		}
	}
}

#SpanLink: {
	ref:         string & !=""
	brief?:      string
	note?:       string
	attributes?: [...#GroupAttributeRef]
}

#Span: {
	legacy_binding_stability?: [string & !=""]: #V2SignalStability
	attribute_entries?: #SpanGroupEntries
	if attribute_entries != _|_ {attributes: close({})}
	deprecated?:  #V2Deprecation
	annotations?: #SpanPolicyAnnotations
	#HasAssociations...
	kind:               #SpanKind
	name:               #SpanName
	stability:          #V2SignalStability
	brief:              string & !=""
	note?:              string
	requirement_level?: #SignalRequirement
	attributes: [string]: #SpanReference
	links?: [...#SpanLink]
}

#Event: {
	attribute_entries?: #GroupEntries
	if attribute_entries != _|_ {attributes: close({})}
	deprecated?:  #V2Deprecation
	annotations?: #EventAnnotations
	#HasAssociations...
	stability:          #EventStability
	brief:              string & !=""
	note?:              string
	requirement_level?: #SignalRequirement
	attributes: [string]: #Reference
}

#EntityPolicyAnnotations:           #SignalPolicyAnnotations
#EntityRefinementPolicyAnnotations: #SignalPolicyAnnotations & {dependency_resolution?: _|_}

#Entity: {
	annotations?:       #EntityPolicyAnnotations
	deprecated?:        #V2Deprecation
	stability:          "stable" | "development"
	brief:              string & !=""
	note?:              string
	requirement_level?: #SignalRequirement
	identity:           [string & !="", ...string & !=""] & list.UniqueItems()
	description: [string]: #Reference
	// Reject invalid base entity bindings before a policy exception can
	// suppress their findings or an artifact can publish.
	for key, _ in description if list.Contains(identity, key) {
		error("attribute \(key) appears in both identity and description")
	}
}

#EntityIdentityPatch: {
	annotations?: #AttributeUseAnnotations
	ref:          string & !=""
	brief?:       string & !=""
	note?:        string
	examples?:    #Examples
}
#EntityRefinement: {
	annotations?: #EntityRefinementPolicyAnnotations
	ref:          string & !=""
	identity?:    [...#EntityIdentityPatch]
	description?: [...(#GroupAttributeRef | #AttributeRemoval)]
	brief?:       string & !=""
	note?:        string
	stability?:   "stable" | "development"
	deprecated?:  #V2Deprecation
}

#V2SignalStability: "stable" | "development" | "alpha" | "beta" | "release_candidate"
#EventStability:    #V2SignalStability
#EventAnnotations:  #SignalPolicyAnnotations
#SignalPolicyAnnotations: {
	#DependencyExclusion...
	code_generation?: #CodeGenerationExclusion
	#SignalPolicyAnnotationNamespaces...
}

// Stock resolves the explicitly supported metric config namespace as JSON data.
// No other annotation namespace inherits this open recursive value type.
#MetricConfigValue: null | bool | number | string | [...#MetricConfigValue] | {[string]: #MetricConfigValue}

#MergeMetricConfig: {
	parent: #MetricConfigValue
	child:  #MetricConfigValue
	let old = parent
	let patch = child
	if (old & {...}) != _|_ && (patch & {...}) != _|_ {
		value: {
			let oldKeys = [for k, _ in old {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				k...
			}]
			let patchKeys = [for k, _ in patch {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				k...
			}]
			for k, v in old if !list.Contains(patchKeys, k) {
				(k): v...
			}
			for k, v in patch {
				(k): {
					if !list.Contains(oldKeys, k) {
						// TODO(cue-fix): under the old semantics the embedding below closed the
						// enclosing struct when the comprehension fired; it no longer does.
						v...
					}
					if list.Contains(oldKeys, k) {
						// TODO(cue-fix): under the old semantics the embedding below closed the
						// enclosing struct when the comprehension fired; it no longer does.
						(#MergeMetricConfig & {
							parent: old[k]...
							child: v...
						}).value...
					}
				}
			}
		}
	}
	if (old & {...}) == _|_ || (patch & {...}) == _|_ {
		value: patch...
	}
}

#MetricPolicyAnnotations: {
	config?: #MetricConfigValue
	#DependencyExclusion...
	#SignalPolicyAnnotationNamespaces...
	code_generation?: __closeAll({
		#CodeGenerationExclusion...
		metric_value_type?: "int" | "double"
	})
}

#SignalPolicyAnnotationNamespaces: {
	naming_conventions?: {policy_exceptions: [...string]}
	compatibility?:      {policy_exceptions?: [...string]}
	stability?:          {policy_exceptions?: [...string]}
}

#EventRefinement: {
	annotations?:         #EventAnnotations
	attributes?:          #MetricRefinementEntries
	ref:                  string & !=""
	brief?:               string & !=""
	note?:                string
	stability?:           #EventStability
	deprecated?:          #V2Deprecation
	entity_associations?: #Associations
}
#EventRefinementMetadata: "brief" | "note" | "stability" | "deprecated" | "annotations"

#MetricImport: {
	schema_url:      #SchemaURL
	leaf_schema_url: #SchemaURL
	name:            string & !=""
}
#MetricImportRequest: {
	#MetricImport...
	peer_schema_url?: #SchemaURL
}
#UpgradePackage: {
	schema_url: #SchemaURL
	attributes: {[string & !=""]: {visible: bool, definition: #Attribute}}
}
#AttributeUpgrade: {original: #UpgradePackage, selected: #UpgradePackage}
#ReleaseURL: {
	url: #SchemaURL
	let parts = strings.Split(url, "/")
	family: strings.Join(list.Take(parts, len(parts)-1), "/")
	let version = strings.Split(parts[len(parts)-1], ".")
	numbers: [for part in version {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		(strconv.Atoi(part & =~"^(0|[1-9][0-9]*)$") & >=0 & <=18446744073709551615)...
	}]
	numbers: [int, int, int]
}
#DependencyGraphURL: #SchemaURL & =~"/(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)$"

// Package evidence, not a second symbol catalog. A manifest establishes
// direct edges. A resolved package establishes its selected wire closure,
// not the edges that produced it. Absent is unknown, [] is known empty.
#DependencyPackageEvidence: {
	direct?:       [...#DependencyGraphURL] & list.UniqueItems()
	wire_closure?: [...#DependencyGraphURL] & list.UniqueItems()
}
#DependencyGraphEvidence: {
	root_schema_url?: #DependencyGraphURL
	direct:           [...#DependencyGraphURL] & list.UniqueItems()
	packages: [#DependencyGraphURL]: #DependencyPackageEvidence
}
#SelectedDependencyGraph: {
	root_schema_url?: #DependencyGraphURL
	direct:           [...#DependencyGraphURL] & list.UniqueItems()
	observed: [#DependencyGraphURL]: [...#DependencyGraphURL] & list.UniqueItems()
	selected_by_family: [string]:    #DependencyGraphURL
	closure: [...#DependencyGraphURL] & list.UniqueItems()
}

// Recursion follows only observed direct edges. In a published-only
// graph a missing package or missing manifest ends traversal; it is not
// evidence that the omitted node has no edges.
#ObserveDependencyBranch: {
	evidence:  #DependencyGraphEvidence
	url:       #DependencyGraphURL
	ancestors: [...string]
	let currentURL = url
	let currentEvidence = evidence
	let path = ancestors
	let release = #ReleaseURL & {url: currentURL}
	trace: [...#DependencyGraphURL]
	// Match the authored stock resolver's ten-node DFS budget when
	// optional observed evidence is supplied beyond package boundaries.
	if len(path) >= 10 {
		trace: error("observed dependency path exceeds ten registry nodes at \(currentURL)")
	}
	if list.Contains(path, release.family) {
		trace: error("circular dependency at \(currentURL)")
	}
	if len(path) < 10 && !list.Contains(path, release.family) && len([for component in release.numbers if component >= 0 {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		component...
	}]) == 3 {
		let nodes = [for k, package in currentEvidence.packages if k == currentURL {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			package...
		}]
		let children = [for package in nodes for k, links in package if k == "direct" for link in links {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			link...
		}]
		trace: list.Concat([
			[currentURL],
			for child in children {
				let next = #ObserveDependencyBranch & {
					evidence: currentEvidence...
					url:       child...
					ancestors: list.Concat([path, [release.family]])
				}

				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				next.trace...
			},
		])
	}
}

#SelectDependencyGraph: {
	input: #DependencyGraphEvidence
	let rootURLs = [for k, rootURL in input if k == "root_schema_url" {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		rootURL...
	}]
	let rootFamilies = [
		for rootURL in rootURLs {
			let root = #ReleaseURL & {
				url: rootURL...
			}
			if len([for component in root.numbers if component >= 0 {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				component...
			}]) == 3 {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				root.family...
			}
		},
	]
	let roots = input.direct

	// Pinned stock treats direct package URLs and their published closures
	// as the candidates. Observed history never chooses a version.
	let claimed = list.Concat([
		roots,
		for url in roots {
			// Required on each direct pre-resolved package; absent can't
			// silently collapse to the empty list.
			//
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			input.packages[url].wire_closure...
		},
	])
	let releaseURLs = {for url in claimed {(url): true}}
	let releases = [for candidateURL, _ in releaseURLs {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		(#ReleaseURL & {
			url: candidateURL...
		})...
	}]
	let families = {for release in releases {(release.family): true}}
	let selected = {
		for family, _ in families {
			let familyReleases = [for release in releases if release.family == family {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				release...
			}]
			let rootClashes = [for rootFamily in rootFamilies if rootFamily == family {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				rootFamily...
			}]
			let majors = {for release in familyReleases {("\(release.numbers[0])"): true}}
			(family): _
			if len(majors) != 1 {
				(family): error("incompatible dependency majors for \(family)")
			}
			if len(rootClashes) > 0 {
				(family): error("dependency closure includes root family \(family)")
			}
			if len(majors) == 1 && len(rootClashes) == 0 {
				let winners = [
					for release in familyReleases
					let newer = [
						for rival in familyReleases
						if rival.numbers[1] > release.numbers[1] ||
							(rival.numbers[1] == release.numbers[1] && rival.numbers[2] > release.numbers[2]) {
							// TODO(cue-fix): under the old semantics the embedding below closed the
							// enclosing struct when the comprehension fired; it no longer does.
							rival.url...
						},
					]
					if len(newer) == 0 && len([for component in release.numbers if component >= 0 {
						// TODO(cue-fix): under the old semantics the embedding below closed the
						// enclosing struct when the comprehension fired; it no longer does.
						component...
					}]) == 3 {
						// TODO(cue-fix): under the old semantics the embedding below closed the
						// enclosing struct when the comprehension fired; it no longer does.
						release.url...
					},
				] & [#DependencyGraphURL]

				(family): winners[0]...
			}
		}
	}
	let knownEdges = {
		for rootURL in rootURLs {
			(rootURL): roots...
		}
		for url, package in input.packages
		for k, children in package if k == "direct" {
			(url): children...
		}
	}

	// Force known-edge cycle/depth checks before exporting any selection.
	let traversed = list.Concat([
		for directURL in roots {
			let branch = #ObserveDependencyBranch & {
				evidence: input...
				url:       directURL...
				ancestors: rootFamilies
			}

			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			branch.trace...
		},
	])
	output: #SelectedDependencyGraph & {
		if len(traversed) >= len(roots) && len(rootFamilies) == len(rootURLs) {
			for rootURL in rootURLs {root_schema_url: rootURL}
			direct:             roots
			observed:           knownEdges
			selected_by_family: selected
			closure: list.SortStrings([for _, url in selected {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				url...
			}])
		}
	}
}

// Lookup identities are kind-qualified. A named refinement ID can
// differ from the base name embedded in the effective payload.
#DependencySymbolKey: {
	kind:      "attribute" | "attribute_group" | "metric" | "span" | "event" | "entity"
	namespace: "base" | "refinement"
	id:        string & !=""
	if kind == "attribute" || kind == "attribute_group" {namespace: "base"}
}
#DependencySymbolEncounter: {
	via:            #DependencyGraphURL
	original_owner: #DependencyGraphURL
}
#DependencySymbolBinding: {
	symbol:         #DependencySymbolKey
	encounters:     [#DependencySymbolEncounter, ...#DependencySymbolEncounter]
	selected_owner: #DependencyGraphURL
}

// Refers to canonical payloads without storing them. A namespace-specific
// caller must validate payload equality or provide a qualified version map
// before consuming the selected owner.
#BindDependencySymbol: {
	graph: #SelectedDependencyGraph
	key:   #DependencySymbolKey
	input: [#DependencySymbolEncounter, ...#DependencySymbolEncounter]
	let rows = input
	let lookup = key
	let ordered = [for via in graph.direct for row in rows if row.via == via {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		row...
	}]
	let uniqueVia = [for row in rows {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		row.via...
	}] & list.UniqueItems()
	let releases = [
		for row in ordered {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			(#ReleaseURL & {
				url: row.original_owner...
			}).family...
		},
	]
	binding: #DependencySymbolBinding & {
		// Comprehensions over an open list can appear empty in the
		// abstract definition. Wait until the caller provides a key.
		if len(lookup.id) > 0 {
			if len(ordered) != len(rows) {error("symbol encounter must come from a direct package: \(lookup.id)")}
			if len(ordered) == len(uniqueVia) {
				symbol:     lookup...
				encounters: ordered
				for family in releases {
					selected_owner: graph.selected_by_family[family]...
				}
			}
		}
	}
}

#ImportedMetricAttribute: {
	#Attribute...
	type:              #ConcreteAttributeType
	requirement_level: #Requirement
	provenance:        {source: #SchemaURL}
}

// Provider-resolved association leaves carry their owner and the exact
// identity found there. This is evidence for an existing binding, not a
// declaration visible to new references authored in the root.
#BoundEntityLeaf: {
	type:       string & !=""
	provenance: {source: #SchemaURL}
	identity:   [__closeAll({#Attribute..., key: string & !="", type: #ConcreteAttributeType}), ...__closeAll({#Attribute..., key: string & !="", type: #ConcreteAttributeType})]
}
#BoundEntityAssociation: (#BoundEntityLeaf & {one_of?: _|_, all_of?: _|_}) |
	{one_of: [#BoundEntityAssociation, ...#BoundEntityAssociation], all_of?: _|_, type?: _|_, provenance?: _|_, identity?: _|_} |
	{all_of: [#BoundEntityAssociation, ...#BoundEntityAssociation], one_of?: _|_, type?: _|_, provenance?: _|_, identity?: _|_}
#ProjectBoundAssociation: {
	input: #BoundEntityAssociation
	value: {
		if input.type != _|_ {
			type: input.type...
			provenance: input.provenance...
		}
		for op, children in input if op == "one_of" || op == "all_of" {
			(op): [for child in children {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				(#ProjectBoundAssociation & {
					input: child...
				}).value...
			}]
		}
	}
	leaves: list.Concat([
		[for field, _ in input if field == "type" {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			(input & #BoundEntityLeaf)...
		}],
		for op, children in input if op == "one_of" || op == "all_of" {
			list.Concat([for child in children {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				(#ProjectBoundAssociation & {
					input: child...
				}).leaves...
			}])
		},
	])
}
#ImportedMetric: {
	instrument:         #Instrument
	unit:               string & !=""
	stability:          "stable" | "development"
	brief:              string & !=""
	requirement_level?: #SignalRequirement
	attributes: [string & !=""]: #ImportedMetricAttribute
	entity_associations?: [...#BoundEntityAssociation]
}
#MetricBranch: {
	schema_url:      #SchemaURL
	leaf_schema_url: #SchemaURL
	candidates:      {[string & !=""]: {origin: #SchemaURL, metric: #ImportedMetric}}
}
#MetricProvider: {
	#MetricImport...
	origin_schema_url?: #SchemaURL
	leaf_observed:      *true | bool
	metric:             #ImportedMetric
}

#EventImportCatalog: {
	schema_url: #DependencyGraphURL
	events: [string]~(ID,_): {
		explicit_requirement: {requirement_level?: #SignalRequirement}
		binding_order:        [...string] & list.UniqueItems()
		resolved:             #ResolvedEvent & {name: ID, provenance?: _|_, entity_associations?: _|_}
	}
}

// Explicit evidence for two unequal-depth routes to one exact owner.
#DiamondMetric: {
	name:               string & !=""
	instrument:         #Instrument
	unit:               string & !=""
	brief:              string & !=""
	note?:              string
	stability:          "stable" | "development"
	requirement_level?: #SignalRequirement
	attributes?:        [{base: 0, requirement_level: #Requirement}] | [{base: 0, requirement_level: #Requirement}, {base: 1, requirement_level: #Requirement}]
}
#DiamondAttribute: {
	#Attribute...
	type: #ScalarType
	key:  string & !=""
}
#DiamondCatalogRow: {#DiamondAttribute..., provenance?: {source: int & >=0}}
#DiamondPackage: {
	manifest: {
		file_format:           "manifest/2.0"
		schema_url:            #DependencyGraphURL
		stability:             "stable" | "development"
		resolved_registry_uri: "resolved.yaml"
		dependencies?:         [...{schema_url: #DependencyGraphURL}]
	}
	wire: {
		file_format:       "resolved/2.0"
		schema_url:        #DependencyGraphURL & manifest.schema_url
		dependencies?:     [...#DependencyGraphURL]
		attribute_catalog: [] | [#DiamondCatalogRow] | [#DiamondCatalogRow, #DiamondCatalogRow]
		registry: {
			attributes:       [] | [0] | [0, 1]
			attribute_groups: []
			spans:            []
			metrics:          [__closeAll({#DiamondMetric..., provenance?: {source: int & >=0}})]
			events:           []
			entities:         []
		}
		refinements: {
			spans:    []
			metrics:  [__closeAll({#DiamondMetric..., id: string, provenance?: {source: int & >=0}})]
			events:   []
			entities: []
		}
	}
}

#ReadSharedLeafDiamond: {
	packages:  #DiamondPackageRoles
	root:      #DependencyGraphURL
	providers: [#DependencyGraphURL, #DependencyGraphURL]
	let p = packages
	let leafURL = p.leaf.manifest.schema_url
	let middleURL = p.middle.manifest.schema_url
	let shortURL = p.short.manifest.schema_url
	let longURL = p.long.manifest.schema_url
	let directURLs = providers
	let urls = [root, leafURL, middleURL, shortURL, longURL] & list.UniqueItems()
	let expected = {
		leaf:   {direct: [], closure: []}
		middle: {direct: [leafURL], closure: [leafURL]}
		short:  {direct: [leafURL], closure: [leafURL]}
		long:   {direct: [middleURL], closure: list.SortStrings([leafURL, middleURL])}
	}
	let clean = {for k, value in p.leaf.wire.registry.metrics[0] if k != "provenance" {
		(k): value...
	}}
	let metricID = clean.name
	let baseAttributes = [for row in p.leaf.wire.attribute_catalog {
		{for field, val in row if field != "provenance" {
			(field): val...
		}}
	}]
	let uses = [for k, v in clean if k == "attributes" for use in v {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		use...
	}]
	let visible = {
		for use in uses {
			let base = baseAttributes[use.base]
			(base.key): {
				for field, val in base if field != "key" {
					(field): val...
				}

				requirement_level: use.requirement_level...
				provenance: {
					source: leafURL...
				}
			}
		}
	}
	let checked = {
		distinct: urls
		// All rows must be consumed exactly once. Publication sorts by stable
		// key, so reject reordered or duplicated catalog rows rather than
		// silently changing their wire indices during replay.
		boundCatalogCount: true & (len(p.leaf.wire.attribute_catalog) == len([for k, entries in p.leaf.wire.registry.metrics[0] if k == "attributes" for entry in entries {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			entry...
		}]))
		let keys = [for row in baseAttributes {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			row.key...
		}]
		canonicalCatalogOrder: keys & list.SortStrings(keys) & list.UniqueItems()
		providerPins:          [shortURL, longURL] & list.SortStrings(directURLs) | [longURL, shortURL] & list.SortStrings(directURLs)
		noSupersession:        list.SortStrings([leafURL, middleURL, shortURL, longURL]) & selected.closure
		nodes: {
			for role, pkg in p {
				let topology = expected[role]
				let row = pkg.wire.registry.metrics[0]
				let self = pkg.wire.refinements.metrics[0]
				let links = [for k, ds in pkg.manifest if k == "dependencies" for dep in ds {
					// TODO(cue-fix): under the old semantics the embedding below closed the
					// enclosing struct when the comprehension fired; it no longer does.
					dep.schema_url...
				}]
				let closureURLs = [for k, ds in pkg.wire if k == "dependencies" for dep in ds {
					// TODO(cue-fix): under the old semantics the embedding below closed the
					// enclosing struct when the comprehension fired; it no longer does.
					dep...
				}]
				(role): {
					wirePin: (pkg.manifest.schema_url & pkg.wire.schema_url)...
					direct: (topology.direct & links)...
					closure: (topology.closure & closureURLs)...
					base: true & (close(clean) == close({for k, value in row if k != "provenance" {
						(k): value...
					}}))
					alias: true & (close(row) == close({for k, value in self if k != "id" {
						(k): value...
					}}))
					refinementID: (metricID & self.id)...
					catalog: baseAttributes & [for attr in pkg.wire.attribute_catalog {
						{for field, val in attr if field != "provenance" {
							(field): val...
						}}
					}]
					catalogOwners: [
						for attr in pkg.wire.attribute_catalog for k, v in attr if k == "provenance" {
							// TODO(cue-fix): under the old semantics the embedding below closed the
							// enclosing struct when the comprehension fired; it no longer does.
							closureURLs[v.source]...
						},
					] & [for _ in baseAttributes if role != "leaf" {
						// TODO(cue-fix): under the old semantics the embedding below closed the
						// enclosing struct when the comprehension fired; it no longer does.
						leafURL...
					}]
					visibleAttributes: (pkg.wire.registry.attributes & [for i, _ in baseAttributes if role == "leaf" {
						// TODO(cue-fix): under the old semantics the embedding below closed the
						// enclosing struct when the comprehension fired; it no longer does.
						i...
					}])...
					if role == "leaf" {
						baseOwner: [] & [for k, value in row if k == "provenance" {
							// TODO(cue-fix): under the old semantics the embedding below closed the
							// enclosing struct when the comprehension fired; it no longer does.
							value...
						}]
					}
					if role != "leaf" {
						baseOwner: [leafURL] & [for k, value in row if k == "provenance" {
							// TODO(cue-fix): under the old semantics the embedding below closed the
							// enclosing struct when the comprehension fired; it no longer does.
							closureURLs[value.source]...
						}]
					}
				}
			}
		}
	}
	let selected = (#SelectDependencyGraph & {
		input: {
			root_schema_url: root
			direct:          directURLs
			packages: {
				for role, pkg in p {
					(pkg.manifest.schema_url): {
						direct: expected[role].direct...
						wire_closure: expected[role].closure...
					}
				}
			}
		}
	}).output
	output: {
		if len(root) > 0 {
			if len(json.Marshal(checked)) > 0 {
				graph:  selected
				metric: clean
				metric_payload: {
					for field, val in clean if field != "attributes" {
						(field): val...
					}
					attributes: visible
				}
				attribute_catalog: baseAttributes
				metric_id:         metricID
				owner:             leafURL
				via:               directURLs
			}
		}
	}
}
#DiamondPackageRoles: {leaf: #DiamondPackage, middle: #DiamondPackage, short: #DiamondPackage, long: #DiamondPackage}

#MixedRelayCatalog: {
	schema_url:   #DependencyGraphURL
	direct:       [#DependencyGraphURL & !=schema_url]
	wire_closure: direct
	rows: [string]~(ID,_): {
		id:                   ID
		owner:                direct[0]
		explicit_requirement: {requirement_level?: #SignalRequirement}
		payload: {
			name: ID
			attributes: [string]: provenance!: source!: owner
			requirement_level: *"recommended" | #SignalRequirement
			explicit_requirement...
		}
	}
} & ({
	kind: "metrics"
	rows: [string]: payload: #ResolvedMetric & {provenance?: _|_, entity_associations?: _|_}
} | {
	kind: "events"
	rows: [string]: payload: #ResolvedEvent & {provenance?: _|_, entity_associations?: _|_}
})

// Up to two relays per signal kind, without version supersession. A two-relay
// metric/event pair may share one exact leaf.
#MixedRelayProviders: ([#DependencyGraphURL, #DependencyGraphURL] |
	[#DependencyGraphURL, #DependencyGraphURL, #DependencyGraphURL] |
	[#DependencyGraphURL, #DependencyGraphURL, #DependencyGraphURL, #DependencyGraphURL]) & list.UniqueItems()

#MixedRelayInput: {
	root:      #DependencyGraphURL
	providers: #MixedRelayProviders
	catalogs: [string]: #MixedRelayCatalog
}

// Keep numeric kinds from the original typed inputs; JSON can write a
// floating-point exponent with integer spelling. Examples and concrete
// enum member values are the only numeric fields in these definitions.
#MixedRelayExampleFloatKinds: {
	input: #Examples
	if (input & [..._]) != _|_ {
		value: [for item in input {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			(#MixedRelayExampleFloatKinds & {
				input: item...
			}).value...
		}]
	}
	if (input & [..._]) == _|_ {
		value: (input & float) != _|_
	}
}

#MixedRelayAttributeWitness: {
	input: {type: #ConcreteAttributeType, examples?: #Examples, ...}
	value: {
		body: json.Unmarshal(json.Marshal(input))
		exampleKinds: [for field, sample in input if field == "examples" {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			(#MixedRelayExampleFloatKinds & {
				input: sample...
			}).value...
		}]
		memberKinds: [for field, kind in input if field == "type" && (kind & {...}) != _|_
		for member in kind.members {(member.value & float) != _|_}]
	}
}

#MixedRelaySelection: {
	input: #MixedRelayInput
	let urls = input.providers
	let branches = [for url in urls {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		input.catalogs[url]...
	}]
	let leafURLs = [for url, _ in {for branch in branches {(branch.direct[0]): true}} {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		url...
	}]
	let sharedLeaf = len(leafURLs) != len(branches)
	let uses = [
		for branch in branches for _, entry in branch.rows for attrKey, attr in entry.payload.attributes {
			key: attrKey
			// Keep the independently authored per-use requirement outside the
			// defining owner's attribute equality proof.
			definition: {for field, val in attr if field != "requirement_level" {
				(field): val...
			}}
		},
	]
	let evidence = {
		direct:          urls
		root_schema_url: input.root
		packages: {
			for branch in branches {
				(branch.schema_url): {
					direct: branch.direct...
					wire_closure: branch.wire_closure...
				}
				(branch.direct[0]): {direct: [], wire_closure: []}
			}
		}
	}
	let selectedGraph = (#SelectDependencyGraph & {input: evidence}).output
	let checks = {
		pins: [for i, url in urls {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			(url & branches[i].schema_url)...
		}]
		exactCatalogs: list.SortStrings(urls) & list.SortStrings([for url, _ in input.catalogs {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			url...
		}])
		distinctNodes:  list.Concat([urls, leafURLs]) & list.UniqueItems()
		noSupersession: list.SortStrings(distinctNodes) & selectedGraph.closure
		if sharedLeaf {
			twoOppositeRelays: 2 & len(branches)
			oneLeaf:           1 & len(leafURLs)
			sharedAttributeDefinitions: [
				for i, first in uses for j, second in uses if i < j && first.key == second.key {
					let firstWitness = (#MixedRelayAttributeWitness & {input: close(first.definition)...}).value
					let secondWitness = (#MixedRelayAttributeWitness & {input: close(second.definition)...}).value

					// TODO(cue-fix): under the old semantics the embedding below closed the
					// enclosing struct when the comprehension fired; it no longer does.
					(true & (firstWitness.body == secondWitness.body &&
						firstWitness.exampleKinds == secondWitness.exampleKinds &&
						firstWitness.memberKinds == secondWitness.memberKinds))...
				},
			]
		}
		bothKinds: ["events", "metrics"] & list.SortStrings([for kind, _ in {for branch in branches {(branch.kind): true}} {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			kind...
		}])
		perKind: {
			for kind in ["events", "metrics"] {
				(kind): <=2 & len([for branch in branches if branch.kind == kind {
					// TODO(cue-fix): under the old semantics the embedding below closed the
					// enclosing struct when the comprehension fired; it no longer does.
					branch...
				}])
			}
		}
		requirementPresence: [
			for branch in branches for _, row in branch.rows {
				let explicit = [for k, requirement in row.explicit_requirement if k == "requirement_level" {
					// TODO(cue-fix): under the old semantics the embedding below closed the
					// enclosing struct when the comprehension fired; it no longer does.
					requirement...
				}]
				if len(explicit) == 0 {
					// TODO(cue-fix): under the old semantics the embedding below closed the
					// enclosing struct when the comprehension fired; it no longer does.
					("recommended" & row.payload.requirement_level)...
				}
				for requirement in explicit {
					// TODO(cue-fix): under the old semantics the embedding below closed the
					// enclosing struct when the comprehension fired; it no longer does.
					(requirement & row.payload.requirement_level)...
				}
			},
		]
	}

	output: {
		dependency_graph: selectedGraph
		offers: {
			for kind in ["metrics", "events"] {
				let eligible = [
					for branch in branches if branch.kind == kind
					for id, entry in branch.rows
					if !(#IsExcluded & {
						input: entry.payload...
					}).value {
						{id: entry.id, row: entry, via: branch.schema_url}
					},
				]
				let names = {for entry in eligible {(entry.id): true}}
				(kind): {
					for name, _ in names {
						(name): [for entry in eligible if entry.id == name {
							// TODO(cue-fix): under the old semantics the embedding below closed the
							// enclosing struct when the comprehension fired; it no longer does.
							entry...
						}]
					}
				}
			}
		}
		if len(json.Marshal(checks)) == 0 {error("mixed relay graph does not match the pinned leaf topology")}
	}
}

#ChooseMixedRelayOffer: {
	graph:        #SelectedDependencyGraph
	key:          #DependencySymbolKey
	shared_owner: *false | bool
	offers: [...{
		id:  key.id
		row: {owner: #DependencyGraphURL, ...}
		via: #DependencyGraphURL
	}]
	let selectedGraph = graph
	let symbol = key
	output: {
		if len(offers) > 1 && !shared_owner {
			error("duplicate mixed relay \(key.kind).\(key.id) from \(strings.Join([for entry in offers {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				entry.row.owner...
			}], ", "))")
		}
		if len(offers) == 1 {
			row: offers[0].row...
			binding: (#BindDependencySymbol & {
				graph: selectedGraph...
				key: symbol...
				input: [{
					via: offers[0].via...
					original_owner: offers[0].row.owner...
				}]
			}).binding...
		}
	}
	if shared_owner && len(offers) == 2 {
		output: {
			row: (offers[0].row & offers[1].row)...
			binding: (#BindDependencySymbol & {
				graph: selectedGraph...
				key:   symbol...
				input: [for selected in offers {{via: selected.via, original_owner: selected.row.owner}}]
			}).binding...
		}
	}
}

// The mixed lane deliberately rejects combinations with other dependency
// shapes. It shares the native selector host and the canonical output.
_mixedRelayPins: [for k, pin in registry if k == "mixed_relay_selectors" {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	pin...
}]
_usesMixedRelaySelectors: len(_mixedRelayPins) > 0
_mixedRelayMetricPatterns: list.Concat([for pin in _mixedRelayPins {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	pin.metrics...
}])
_mixedRelayEventPatterns: list.Concat([for pin in _mixedRelayPins {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	pin.events...
}])

_sharedLeafDiamondInputs: [for k, witness in dependencyInputs if k == "sharedLeafDiamond" {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	witness...
}]
_hasSharedLeafDiamond: len(_sharedLeafDiamondInputs) > 0
_mixedRelay: {
	for pin in _mixedRelayPins {
		if !_hasSharedLeafDiamond {
			if len(pin.events) == 0 {error("mixed relay requires event selector patterns")}

			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			(#MixedRelaySelection & {
				input: {
					root: publication.schema_url...
					providers: pin.providers...
					catalogs: dependencyInputs.mixedRelayCatalogs...
				}
			}).output...
		}
		for rawWitness in _sharedLeafDiamondInputs {
			if len(pin.events) > 0 {error("shared-leaf diamond supports metric selectors only")}
			if len([for k, _ in dependencyInputs.mixedRelayCatalogs {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				k...
			}]) > 0 {
				error("shared-leaf diamond cannot combine with mixed relay catalogs")
			}
			let proof = (#ReadSharedLeafDiamond & {
				packages: rawWitness...
				root: publication.schema_url...
				providers: pin.providers...
			}).output

			// Bind the conditional proof's concrete metric key before creating
			// the dynamic offer field. A selected proof requires exactly one key.
			let metricIDs = [for key, id in proof if key == "metric_id" {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				id...
			}] & [string & !=""]
			for metricID in metricIDs {
				dependency_graph: proof.graph...
				offers: {
					events: {}
					metrics: (metricID): [
						for branchURL in proof.via {
							id:  metricID
							via: branchURL
							row: {
								owner: proof.owner
								explicit_requirement: {for k, req in proof.metric if k == "requirement_level" {
									(k): req...
								}}
								payload: {
									requirement_level: (*"recommended" | #SignalRequirement)...
									proof.metric_payload...
								}
							}
						},
					]
				}
			}
		}
	}
}
_mixedRelayMetricNames: list.Concat([for _ in _mixedRelayPins {[for n, _ in _mixedRelay.offers.metrics {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	n...
}]}])
_mixedRelayEventNames: list.Concat([for _ in _mixedRelayPins {[for n, _ in _mixedRelay.offers.events {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	n...
}]}])
_mixedRelayMetrics: {
	if _usesMixedRelaySelectors {
		for name, _ in _selectedMetricNames {
			(name): (#ChooseMixedRelayOffer & {
				graph: _mixedRelay.dependency_graph...
				key: {
					kind:      "metric"
					namespace: "base"
					id: name...
				}
				shared_owner: _hasSharedLeafDiamond...
				offers: _mixedRelay.offers.metrics[name]...
			}).output...
		}
	}
}
_mixedRelayEvents: {
	if _usesMixedRelaySelectors {
		for name, _ in _eventNamesSelected {
			(name): (#ChooseMixedRelayOffer & {
				graph: _mixedRelay.dependency_graph...
				key: {
					kind:      "event"
					namespace: "base"
					id: name...
				}
				offers: _mixedRelay.offers.events[name]...
			}).output...
		}
	}
}

registry: close({
	association_provider?: #SchemaURL
	attributes: [string]:              #LocalAttribute
	attribute_groups: [string & !=""]: #AttributeGroup
	// Exact V1 private helper reference flags, consumed only by span bindings.
	legacy_helper_sampling?: [string & !=""]: [string & !=""]: bool
	// Internal mixed-V1 source overlay. Never an authored V2 group field.
	legacy_authored_note_clears?: {
		helper?: #AuthoredNoteClearOwners
		metric?: #AuthoredNoteClearOwners
	}
	legacy_helper_replace_attribute_annotations?: [string & !=""]: [string & !=""]: #AttributeUseAnnotations
	metrics: {[string]: #Metric}
	metric_refinements: [string & !=""]: #MetricRefinement
	spans:            {[string & !=""]: #Span}
	span_refinements: {[string & !=""]: #SpanRefinement}
	events:           {[string & !=""]: #Event}
	entities:         {[string & !=""]: #Entity}
	entity_refinements: [string & !=""]: #EntityRefinement
	event_refinements:        {[string & !=""]: #EventRefinement}
	event_parent?:            #EventParentPin
	event_refinement_parent?: #NamedEventRefinementPin
	attribute_dependency?:    #SchemaURL
	// Exact direct pins for independent, dependency-free attribute providers.
	// No remote discovery or compatible-version choice is implied.
	attribute_dependencies?: [#SchemaURL, #SchemaURL, ...#SchemaURL] & list.UniqueItems()
	// Exactly two direct attribute branches may share one observed leaf.
	attribute_shared_leaf?:    #SchemaURL
	group_dependency?:         #GroupDependency
	group_attribute_upgrade?:  #SchemaURL
	metric_attribute_upgrade?: #SchemaURL
	metric_import?:            #MetricImportRequest
	event_selectors?: {
		provider_schema_url: #DependencyGraphURL
		patterns:            [string & !="", ...string & !=""]
	}
	mixed_relay_selectors?: {
		providers: #MixedRelayProviders
		metrics:   [string & !="", ...string & !=""]
		events:    [...(string & !="")]
	}
	metric_selectors?: {
		providers: [#SchemaURL, ...#SchemaURL] & list.UniqueItems()
		patterns:  [string & !="", ...string & !=""]
	}
})

#ExternalEntity: {
	type:     string & !=""
	identity: [#ResolvedIdentityComponent, ...#ResolvedIdentityComponent]
	stability_evidence?: {
		value: #V2SignalStability
		provenance: source: #SchemaURL
	}
}
#AssociationProvider: {
	schema_url: #SchemaURL
	let owner = schema_url
	entities: struct.MinFields(1) & {
		[string & !=""]~(ID,_): #ExternalEntity & {
			type: ID
			stability_evidence?: provenance: source: owner
		}
	}
}

// Provider facts are supplied by the local readers; this path does not
// discover remote dependencies or choose compatible versions.
#AttributeProvider: {
	schema_url:       #SchemaURL
	leaf_schema_url?: #SchemaURL
	// Observed use-site payloads never feed the visible attribute catalog.
	// A directly pinned shared leaf must agree with both relay observations.
	observed_leaf_attributes?: struct.MinFields(1) & {[string & !=""]: #Attribute}
	attributes: struct.MinFields(1) & {
		[string & !=""]: #Attribute & {
			annotations?: {dependency_resolution?: {exclude: false}}
		}
	}
}

dependencyInputs: close({
	associationProvider?: #AssociationProvider
	attributeProvider?:   #AttributeProvider
	attributeProviders: [#SchemaURL]~(Owner,_): #AttributeProvider & {schema_url: Owner}
	groupProvider?:  #GroupProvider
	metricProvider?: #MetricProvider
	metricPeer?:     #MetricProvider
	metricCatalogs:  {[string & !=""]: #MetricBranch}
	mixedRelayCatalogs: [#DependencyGraphURL]: #MixedRelayCatalog
	sharedLeafDiamond?:       #DiamondPackageRoles
	attributeUpgrade?:        #AttributeUpgrade
	groupAttributeUpgrade?:   #AttributeUpgrade
	eventImportCatalog?:      #EventImportCatalog
	eventParentSnapshot?:     #PublishedEventParent
	eventRefinementSnapshot?: #PublishedEventRefinementSnapshot
	eventParentUpgrade?:      #EventParentUpgrade
})
_providerInputs: [
	for k, provider in dependencyInputs if k == "attributeProvider" {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		provider...
	},
	for _, provider in dependencyInputs.attributeProviders {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		provider...
	},
]
_metricProviderInputs: [
	for k, provider in dependencyInputs
	if k == "metricProvider" || k == "metricPeer" {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		provider...
	},
]
_expectedMetricImports: [for k, pin in registry if k == "metric_import" {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	pin...
}]
_expectedMetricProviders: list.Concat([
	for pin in _expectedMetricImports {
		[
			{
				schema_url: pin.schema_url...
				leaf_schema_url: pin.leaf_schema_url...
				name: pin.name...
			},
			for k, peer in pin if k == "peer_schema_url" {
				{schema_url: peer, leaf_schema_url: pin.leaf_schema_url, name: pin.name}
			},
		]
	},
])
_observedMetricImports: [
	for provider in _metricProviderInputs {
		{schema_url: provider.schema_url, leaf_schema_url: provider.leaf_schema_url, name: provider.name}
	},
]
_expectedProviderURLs: [for pin in _expectedMetricProviders {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	pin.schema_url...
}] & list.UniqueItems()
_observedProviderURLs: [for pin in _observedMetricImports {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	pin.schema_url...
}] & list.UniqueItems()
_importPinMatches: true &
	(list.SortStrings(_expectedProviderURLs) == list.SortStrings(_observedProviderURLs)) &
	(len([for pin in _expectedMetricProviders if list.Contains(_observedMetricImports, pin) {1}]) == len(_expectedMetricProviders))
let selections = [for k, request in registry if k == "metric_selectors" {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	request...
}]
_metricSelectorPatterns: list.Concat([_mixedRelayMetricPatterns, for request in selections {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	request.patterns...
}])
let catalogURLs = list.SortStrings([for url, _ in dependencyInputs.metricCatalogs {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	url...
}])
let selectedURLs = list.SortStrings(list.Concat([for request in selections {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	request.providers...
}]))
_catalogPinsMatch: true & (catalogURLs == selectedURLs)
_dependencyMode: false & (
	(len(_providerInputs) > 0 && (len(_expectedMetricProviders) > 0 || len(selections) > 0)) ||
		(len(_expectedMetricProviders) > 0 && len(selections) > 0))
_catalogChecks: [
	for url, branch in dependencyInputs.metricCatalogs {
		{
			pin: url & branch.schema_url & !=branch.leaf_schema_url
			candidates: [for _, c in branch.candidates {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				(true & list.Contains([url, branch.leaf_schema_url], c.origin))...
			}]
			useOrigins: [for _, c in branch.candidates for _, attr in c.metric.attributes {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				(true & list.Contains([url, branch.leaf_schema_url], attr.provenance.source))...
			}]
		}
	},
]
// The host matches whole names with Weaver's globset grammar; one row per
// selector occurrence, including empty rows. CUE owns publication decisions.
metricSelectorInput: {
	patterns: _metricSelectorPatterns
	names: list.SortStrings([for name, _ in {
		for _, branch in dependencyInputs.metricCatalogs for name, _ in branch.candidates {(name): true}
		for name in _mixedRelayMetricNames {(name): true}
	} {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		name...
	}])
}
_metricGlobMatches: [...[...string]]
if len(_metricSelectorPatterns) == 0 {_metricGlobMatches: []}
_selectorMatchCount: len(_metricSelectorPatterns) & len(_metricGlobMatches)
_selectedMetricNames: {
	for row in _metricGlobMatches for name in row {(name): true}
}
unmatchedMetricSelectors: [
	for i, pattern in _metricSelectorPatterns if len(_metricGlobMatches[i]) == 0 {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		pattern...
	}
]
_metricBranches: [
	for provider in _metricProviderInputs {{schema_url: provider.schema_url, leaf_schema_url: provider.leaf_schema_url, leaf_observed: provider.leaf_observed}},
	for _, branch in dependencyInputs.metricCatalogs {{schema_url: branch.schema_url, leaf_schema_url: branch.leaf_schema_url, leaf_observed: true}},
]
// One already-staged compatible version pair on a single observed branch.
// The root requests the newer URL directly; the branch pinned the original.
let upgrades = [for k, v in dependencyInputs if k == "attributeUpgrade" {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	v...
}]
let expectedUpgrades = [for k, v in registry if k == "metric_attribute_upgrade" {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	v...
}]
let selectedUpgradeURLs = [for u in upgrades {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	u.selected.schema_url...
}]
_upgradePinsMatch: true & (selectedUpgradeURLs == expectedUpgrades)
_upgradeTopology: [
	for u in upgrades {
		{
			let original = (#ReleaseURL & {
				url: u.original.schema_url...
			})
			let selected = (#ReleaseURL & {
				url: u.selected.schema_url...
			})
			branchCount:      1 & len(_metricBranches)
			catalogCount:     1 & len(selections)
			originalLeaf:     u.original.schema_url & _metricBranches[0].leaf_schema_url
			distinctBranch:   false & (_metricBranches[0].schema_url == selected.url)
			observedOriginal: true & _metricBranches[0].leaf_observed
			sameFamily:       original.family & selected.family
			sameMajor:        original.numbers[0] & selected.numbers[0]
			higherVersion: true & (
				selected.numbers[1] > original.numbers[1] ||
					(selected.numbers[1] == original.numbers[1] && selected.numbers[2] > original.numbers[2]))
		}
	},
]
_effectiveMetricBranches: [
	for branch in _metricBranches {
		{
			schema_url:    branch.schema_url
			leaf_observed: branch.leaf_observed
			if len(upgrades) == 0 {
				leaf_schema_url: branch.leaf_schema_url...
			}
			for u in upgrades {
				leaf_schema_url: u.selected.schema_url...
			}
		}
	},
]

_importChecks: [
	for provider in _metricProviderInputs {
		{
			uniqueProvider: true & (provider.schema_url != provider.leaf_schema_url)
			uniqueName: false & list.Contains([for name, _ in registry.metrics {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				name...
			}], provider.name)
			for k, url in provider if k == "origin_schema_url" {
				originIsInBranch: true & list.Contains([provider.schema_url, provider.leaf_schema_url], url)
			}
			useOrigins: [
				for _, attribute in provider.metric.attributes {
					// TODO(cue-fix): under the old semantics the embedding below closed the
					// enclosing struct when the comprehension fired; it no longer does.
					(true & list.Contains([provider.schema_url, provider.leaf_schema_url], attribute.provenance.source))...
				},
			]
		}
	},
]
_offlineImportChecks: [
	for provider in _metricProviderInputs if !provider.leaf_observed {{
		metricOwnedByMiddle: [
			for field, url in provider if field == "origin_schema_url" {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				(provider.schema_url & url)...
			},
		]
		attributesOwnedByMiddle: [
			for _, attr in provider.metric.attributes {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				(provider.schema_url & attr.provenance.source)...
			},
		]
	}},
]
_groupPins: [for key, pin in registry if key == "group_dependency" {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	pin...
}]
_groupProviders: [for key, provider in dependencyInputs if key == "groupProvider" {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	provider...
}]
_groupProviderPinMatches: true & (
	_groupPins == [for provider in _groupProviders {{schema_url: provider.schema_url, group: provider.group}}])
let groupUpgrades = [for k, v in dependencyInputs if k == "groupAttributeUpgrade" {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	v...
}]
let selectedGroupURLs = [for u in groupUpgrades {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	u.selected.schema_url...
}]
_groupUpgradePins: true & (selectedGroupURLs == [for k, v in registry if k == "group_attribute_upgrade" {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	v...
}])
_groupUpgradeTopology: [
	for u in groupUpgrades {
		let original = (#ReleaseURL & {
			url: u.original.schema_url...
		})
		let selected = (#ReleaseURL & {
			url: u.selected.schema_url...
		})
		providerCount:    1 & len(_groupProviders)
		originalMember:   u.original.schema_url & _groupProviders[0].member_schema_url
		distinctOriginal: false & (_groupProviders[0].schema_url == original.url)
		distinctGroup:    false & (_groupProviders[0].schema_url == selected.url)
		sameFamily:       original.family & selected.family
		sameMajor:        original.numbers[0] & selected.numbers[0]
		higherVersion: true & (
			selected.numbers[1] > original.numbers[1] ||
				(selected.numbers[1] == original.numbers[1] && selected.numbers[2] > original.numbers[2]))
		// Internal wrappers can defer their binding until a consumer. Keep
		// that separate from this direct-group upgrade scope.
		noLocalGroups: 0 & len(_declaredGroupIDs)
	},
]
_groupProviderScope: [
	for provider in _groupProviders {
		noOtherDependencyMode: 0 & len(list.Concat([_providerURLs, _expectedProviderURLs, catalogURLs, selectedUpgradeURLs]))
		if provider.member_schema_url == _|_ {
			groupUpgradeCount: 0 & len(groupUpgrades)
			owners: [for _, attr in provider.attributes {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				(provider.schema_url & attr.provenance.source)...
			}]
		}
		if provider.member_schema_url != _|_ {
			groupUpgradeCount: 1 & len(groupUpgrades)
			owners: [for _, attr in provider.attributes {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				(provider.member_schema_url & attr.provenance.source)...
			}]
		}
	},
]
_groupProviderURLs: [for pin in _groupPins {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	pin.schema_url...
}]
_associationProviderPins: [for key, url in registry if key == "association_provider" {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	url...
}]
_associationProviders: [for key, input in dependencyInputs if key == "associationProvider" {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	input...
}]
_associationProviderURLs: [for input in _associationProviders {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	input.schema_url...
}]
_associationProviderChecks: {
	pin: _associationProviderPins & _associationProviderURLs
	if len(_associationProviderPins) != 0 {
		otherDependencies: 0 & len(list.Concat([_providerURLs, _expectedProviderURLs, catalogURLs,
			selectedUpgradeURLs, _groupProviderURLs, selectedGroupURLs, _eventParentURLs,
			_namedEventRefinementURLs, _eventSelectorURLs, [for ref in _mixedRelayMetricPatterns {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				ref...
			}]]))
		if sourcePublication != _|_ {
			distinctOwner: true & (sourcePublication.schema_url != _associationProviderPins[0])
		}
	}
}
_directDependencyURLs: list.SortStrings(list.Concat([_associationProviderPins, _providerURLs, _expectedProviderURLs, catalogURLs, selectedUpgradeURLs, _groupProviderURLs, selectedGroupURLs, _eventParentURLs, _namedEventRefinementURLs, _eventSelectorURLs]))
_dependencyURLSet: {
	for url in _directDependencyURLs {(url): true}
	for provider in _effectiveMetricBranches {(provider.leaf_schema_url): true}
	for leaf in _attributeLeafPins {(leaf): true}
}
_dependencyURLs: list.SortStrings([for url, _ in _dependencyURLSet {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	url...
}])

// The existing exact metric reader qualifies a published branch with one
// manifest edge and the same sole wire owner. Use that evidence without
// duplicating the metric payload or reading closure members as direct.
_pinnedMetricUsesDependencyKernel: len(_expectedMetricProviders) > 0 &&
	len(_directDependencyURLs) == len(_expectedProviderURLs) && len(upgrades) == 0
_pinnedMetricDependencySelection: {
	if _pinnedMetricUsesDependencyKernel {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		(#SelectDependencyGraph & {
			input: {
				direct: _directDependencyURLs...
				if publication != _|_ {root_schema_url: publication.schema_url}
				packages: {
					for branch in _metricBranches {
						(branch.schema_url): {
							direct:       [branch.leaf_schema_url]
							wire_closure: [branch.leaf_schema_url]
						}
						if branch.leaf_observed {
							(branch.leaf_schema_url): {direct: [], wire_closure: []}
						}
					}
				}
			}
		}).output...
	}
}

_metricCandidates: [
	for provider in _metricProviderInputs {
		{
			name:            provider.name
			encountered_via: provider.schema_url
			allowed_origins: [provider.schema_url, provider.leaf_schema_url]
			origin:          (*provider.schema_url | #SchemaURL)...
			for k, url in provider if k == "origin_schema_url" {
				origin: url...
			}
			metric: provider.metric
		}
	},
	for _, branch in dependencyInputs.metricCatalogs
	for metricName, candidate in branch.candidates
	if list.Contains([for selected, _ in _selectedMetricNames {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		selected...
	}], metricName) {
		{name: metricName, encountered_via: branch.schema_url, origin: candidate.origin, metric: candidate.metric, allowed_origins: [branch.schema_url, branch.leaf_schema_url]}
	},
]
// Group by canonical name only after accounting for each selector. Two paths
// to the same owner must carry identical resolved payloads.
_importedMetricNames: list.SortStrings([for name, _ in {
	for candidate in _metricCandidates {(candidate.name): true}
} {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	name...
}])
_importedMetrics: [
	for name in _importedMetricNames {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		[for candidate in _metricCandidates if candidate.name == name {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			candidate...
		}][0]...
	},
]
_metricOwnersAgree: {
	for chosen in _importedMetrics for candidate in _metricCandidates
	if chosen.name == candidate.name {
		(chosen.name): true & (chosen.origin == candidate.origin)
	}
}
_metricPayloadsAgree: {
	for chosen in _importedMetrics for candidate in _metricCandidates
	if chosen.name == candidate.name {
		(chosen.name): true & (chosen.metric == candidate.metric)
	}
}
// The receipt and metric projection use the same selected owner. The
// exact lane can collapse a diamond only when origin and payload agree.
_pinnedMetricSymbolBindings: {
	if _pinnedMetricUsesDependencyKernel {
		for metric in _importedMetrics {
			let metricName = metric.name
			if _importPinMatches && len(json.Marshal(_importChecks)) > 0 && len(json.Marshal(_offlineImportChecks)) > 0 &&
				_metricOwnersAgree[metricName] && _metricPayloadsAgree[metricName] {
				(metricName): (#BindDependencySymbol & {
					graph: _pinnedMetricDependencySelection...
					key: {
						kind:      "metric"
						namespace: "base"
						id: metricName...
					}
					input: [
						for candidate in _metricCandidates if candidate.name == metricName {
							{via: candidate.encountered_via, original_owner: candidate.origin}
						},
					]
				}).binding...
			}
		}
	}
}
_catalogNoLocalCollision: {
	for name, _ in _selectedMetricNames {
		(name): false & list.Contains([for local, _ in registry.metrics {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			local...
		}], name)
	}
}

// CUE 0.18 struct equality considers equal-valued integers and floats
// interchangeable. Preserve the earlier wire-kind comparison for typed
// examples, including nested arrays and floats written with an exponent.
#RebindExampleFloatKinds: {
	input: #Examples
	if (input & [..._]) != _|_ {
		value: [for item in input {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			(#RebindExampleFloatKinds & {
				input: item...
			}).value...
		}]
	}
	if (input & [..._]) == _|_ {
		value: (input & float) != _|_
	}
}

// Compare optional metadata as objects, so omission is never confused with
// an explicit empty value. An explicit copy of the old value is inheritance.
#RebindMetricAttribute: {
	key:      string
	use:      #ImportedMetricAttribute
	original: #UpgradePackage
	selected: #UpgradePackage
	let originalEntry = original.attributes[key]
	let selectedEntry = selected.attributes[key]
	let inherited = originalEntry.definition
	let replacement = selectedEntry.definition
	value: #ImportedMetricAttribute & {
		type:              replacement.type
		stability:         replacement.stability
		requirement_level: use.requirement_level
		provenance: source: selected.schema_url
		for field in ["brief", "note", "examples", "annotations"] {
			let originalField = close({for k, v in inherited if k == field {
				(k): v...
			}})
			let useField = close({for k, v in use if k == field {
				(k): v...
			}})

			// Force concrete comparison without using JSON string ordering
			// or replacing the original typed values in the output.
			let originalValue = json.Unmarshal(json.Marshal(originalField))
			let useValue = json.Unmarshal(json.Marshal(useField))
			let originalKinds = [for k, sample in inherited if k == field && field == "examples" {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				(#RebindExampleFloatKinds & {
					input: sample...
				}).value...
			}]
			let useKinds = [for k, sample in use if k == field && field == "examples" {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				(#RebindExampleFloatKinds & {
					input: sample...
				}).value...
			}]
			let same = originalValue == useValue && originalKinds == useKinds
			if !same {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				useField...
			}
			if same {
				for k, v in replacement if k == field {
					(k): v...
				}
			}
		}
	}
}

// Validate visibility explicitly: projecting just the definition can leave
// an unrelated failing field unevaluated.
_upgradeAttributeVisibility: {
	for u in upgrades for metric in _importedMetrics
	for attrKey, attr in metric.metric.attributes if attr.provenance.source == u.original.schema_url {
		(u.original.schema_url): (u.selected.schema_url): (attrKey): {
			original: (true & u.original.attributes[attrKey].visible)...
			selected: (true & u.selected.attributes[attrKey].visible)...
		}
	}
}
_upgradeMetricOwner: [
	for u in upgrades for metric in _importedMetrics {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		(false & (metric.origin == u.original.schema_url))...
	},
]
_upgradeEntityAssociations: [
	for _ in upgrades for metric in _importedMetrics
	for field, refs in metric.metric if field == "entity_associations" {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		(0 & len(refs))...
	},
]
_metricAssociationLeaves: {
	for metric in _importedMetrics {
		(metric.name): list.Concat([
			for field, refs in metric.metric if field == "entity_associations" {
				list.Concat([for ref in refs {
					// TODO(cue-fix): under the old semantics the embedding below closed the
					// enclosing struct when the comprehension fired; it no longer does.
					(#ProjectBoundAssociation & {
						input: ref...
					}).leaves...
				}])
			},
		])
	}
}
_importedAssociationOriginChecks: [
	for provider in _metricCandidates
	for field, refs in provider.metric if field == "entity_associations"
	for ref in refs for leaf in (#ProjectBoundAssociation & {
		input: ref...
	}).leaves {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		(true & list.Contains(provider.allowed_origins, leaf.provenance.source))...
	},
]

// Lookups are indexed by the leaf's resolved identity, not by the root's
// entity type. No fallback to a local entity or to a re-export is implied.
_externalEntityTargets: {
	for provider in _associationProviders {
		(provider.schema_url): provider.entities...
	}
	for _, leaves in _metricAssociationLeaves for leaf in leaves {
		(leaf.provenance.source): (leaf.type): {
			type: leaf.type...
			identity: leaf.identity...
		}
	}
}

_effectiveImportedMetrics: [
	for row in _importedMetrics {
		{
			name:   row.name
			origin: row.origin
			metric: {
				for k, value in row.metric if k != "attributes" {
					(k): value...
				}
				attributes: {
					for attrKey, attr in row.metric.attributes {
						if len(upgrades) == 0 {
							(attrKey): attr...
						}
						for u in upgrades {
							if attr.provenance.source != u.original.schema_url {
								(attrKey): attr...
							}
							if attr.provenance.source == u.original.schema_url {
								(attrKey): (#RebindMetricAttribute & {
									key: attrKey...
									use: attr...
									original: u.original...
									selected: u.selected...
								}).value...
							}
						}
					}
				}
			}
		}
	},
]

_metricSourceRequirements: {
	for name, entry in _mixedRelayMetrics {
		(name): entry.row.explicit_requirement...
	}
	for name, metric in registry.metrics {
		(name): {for k, v in metric if k == "requirement_level" {
			(k): v...
		}}
	}
	for provider in _importedMetrics {
		(provider.name): {for k, v in provider.metric if k == "requirement_level" {
			(k): v...
		}}
	}
}
_expectedProviders: [
	for k, url in registry if k == "attribute_dependency" {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		url...
	},
	for k, urls in registry if k == "attribute_dependencies" for url in urls {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		url...
	},
]
_providerURLs: [for provider in _providerInputs {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	provider.schema_url...
}] & list.UniqueItems()
_providerMatches: list.SortStrings(_expectedProviders) & list.SortStrings(_providerURLs)
_attributeLeafPins: [for k, leaf in registry if k == "attribute_shared_leaf" {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	leaf...
}]
_attributeProviderLeafClaims: [
	for provider in _providerInputs for k, leaf in provider if k == "leaf_schema_url" {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		leaf...
	},
]
_attributeDirectLeafPins: [for leaf in _attributeLeafPins if list.Contains(_expectedProviders, leaf) {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	leaf...
}]
_attributeOrderedDirect: [...#SchemaURL]
if len(_attributeDirectLeafPins) == 1 {
	// Stock keeps authored manifest order, independently of wire closure order.
	//
	_attributeOrderedDirect: _expectedProviders...
}
if len(_attributeDirectLeafPins) == 0 {
	_attributeOrderedDirect: _directDependencyURLs...
}
_attributeProviderMode: {
	if len(_attributeLeafPins) == 0 {
		noLeafClaims: 0 & len(_attributeProviderLeafClaims)
	}
	for leaf in _attributeLeafPins {
		let directLeaf = list.Contains(_expectedProviders, leaf)
		let expectedCount = 2 + len(_attributeDirectLeafPins)
		directCount: expectedCount & len(_directDependencyURLs) & len(dependencyInputs.attributeProviders)
		leafClaims: ([leaf, leaf] & _attributeProviderLeafClaims)...
		branchFacts: {
			for owner, branch in dependencyInputs.attributeProviders {
				(owner): {
					if owner != leaf {
						branchPin: leaf & branch.leaf_schema_url
						if directLeaf {
							let definitions = dependencyInputs.attributeProviders[leaf].attributes
							let observed = [
								for k, value in branch if k == "observed_leaf_attributes" {
									// TODO(cue-fix): under the old semantics the embedding below closed the
									// enclosing struct when the comprehension fired; it no longer does.
									value...
								},
							] & [struct.MinFields(1)]
							witnessCount: 1 & len(observed)
							if len(observed) == 1 {
								let matches = [
									for key, attr in definitions for seenKey, seenAttr in observed[0]
									if key == seenKey && attr == seenAttr {
										// TODO(cue-fix): under the old semantics the embedding below closed the
										// enclosing struct when the comprehension fired; it no longer does.
										key...
									},
								]
								matchedDefinitions: [for key, _ in definitions {
									// TODO(cue-fix): under the old semantics the embedding below closed the
									// enclosing struct when the comprehension fired; it no longer does.
									key...
								}] & matches
							}
						}
					}
					if owner == leaf {
						isLeaf: false & (branch.leaf_schema_url != _|_)
					}
				}
			}
		}
		if sourcePublication != _|_ {
			notRoot: false & (sourcePublication.schema_url == leaf)
		}
	}
	if registry.attribute_dependencies != _|_ {
		legacyPin:   false & (registry.attribute_dependency != _|_)
		legacyInput: false & (dependencyInputs.attributeProvider != _|_)
		for owner, _ in dependencyInputs.attributeProviders if sourcePublication != _|_ {
			(owner): true & (owner != sourcePublication.schema_url)
		}
	}
	if registry.attribute_dependencies == _|_ {
		multipleInputs: 0 & len(dependencyInputs.attributeProviders)
	}
}

// A provider or baseline can contain only attribute definitions. Reject
// wholly empty declarations, not valid attribute-only registries.
_requiredSignals: [string, ...string] & list.Concat([
	_localAttributeKeys,
	[for id, _ in registry.entities {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		id...
	}],
	[for id, _ in registry.metrics {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		id...
	}],
	[for id, _ in registry.events {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		id...
	}],
	[for id, _ in registry.spans {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		id...
	}],
	[if _usesVerifiedStagedSpan {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		_verifiedStagedSpanImport.binding.symbol.id...
	}],
	[if _usesVerifiedStagedPublicGroup {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		_verifiedStagedPublicGroupImports[0].binding.symbol.id...
	}],
	[if _usesStagedBaseSelectors for id, _ in _verifiedStagedBaseSelectors.metrics {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		id...
	}],
	[if _usesStagedBaseSelectors for id, _ in _verifiedStagedBaseSelectors.spans {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		id...
	}],
	[if _usesStagedBaseSelectors if _verifiedStagedBaseSelectors.events != _|_ for id, _ in _verifiedStagedBaseSelectors.events {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		id...
	}],
	[if _usesPairedStagedMetric {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		_verifiedStagedSpanImport.metric.binding.symbol.id...
	}],
	[for candidate in _importedMetrics {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		candidate.name...
	}],
	_metricSelectorPatterns,
	_eventSelectorPatterns,
	[for pin in _eventParentPins {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		pin.event...
	}],
	[for pin in _namedEventRefinementPins {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		pin.id...
	}],
	_declaredGroupIDs,
])

_localAttributeKeys: [for key, _ in registry.attributes {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	key...
}]
_providerAttributes: {
	for provider in _providerInputs for key, value in provider.attributes {
		(key): value...
	}
}
_providerNoShadowing: {
	for key, _ in _providerAttributes {(key): false & list.Contains(_localAttributeKeys, key)}
}
_localDefinitions: {
	for key, attr in registry.attributes {
		(key): (#NormalizeAttribute & {
			input: attr...
		}).value...
	}
}
// NOTE(cue-fix): the __reclose wrapper below may not be needed: it only closes
// the struct if one of the spread values in it is a closed struct.
_effectiveAttributes: __reclose({
	_localDefinitions...
	for key, attr in _providerAttributes {
		(key): (#NormalizeAttribute & {
			input: attr...
		}).value...
	}
})
_attributeOrigins: {
	for provider in _providerInputs for key, _ in provider.attributes {
		(key): provider.schema_url...
	}
}

// Check actual declarations; a pattern alone can provide an incomplete
// attribute when evaluating an index into a closed registry.
_declaredAttributeKeys: [for key, _ in _effectiveAttributes {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	key...
}]
_declaredReferences: {
	for kind, signals in {
		metrics: registry.metrics...
		spans: registry.spans...
		events: registry.events...
	} {
		(kind): {
			for id, signal in signals {
				(id): {
					for key, _ in signal.attributes {
						(key): true & list.Contains(_declaredAttributeKeys, key)
					}
				}
			}
		}
	}
}

_entityAttributeRefs: {
	for entityType, entity in registry.entities {
		(entityType): {
			identity: {
				for key in entity.identity {(key): true & list.Contains(_localAttributeKeys, key)}
			}
			description: {
				for key, _ in entity.description {(key): true & list.Contains(_declaredAttributeKeys, key)}
			}
		}
	}
}
_eventRefinementRefs: {
	if !_usesEventSelectors {
		let names = list.Concat([_localEventNames, [for pin in _eventParentPins {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			pin.event...
		}], [for pin in _namedEventRefinementPins {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			pin.id...
		}]])
		for id, ref in registry.event_refinements {
			(id): {
				parent:   true & list.Contains(names, ref.ref)
				distinct: true & !list.Contains(names, id)
			}
		}
	}
}

#ResolveAttribute: {
	base: #ResolvedAttributeDefinition
	key:  string
	ref:  #Reference
	value: {
		type:      base.type
		stability: base.stability
		if ref.brief != _|_ {
			brief: ref.brief...
		}
		if ref.brief == _|_ {
			brief: base.brief...
		}
		if list.Contains([for name, _ in _attributeOrigins {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			name...
		}], key) {
			provenance: {
				source: _attributeOrigins[key]...
			}
		}
		requirement_level: ref.requirement_level
		for k, v in base if k == "deprecated" || (k == "annotations" && ref.annotations == _|_) {
			(k): v...
		}
		if ref.annotations != _|_ {
			let mergedAnnotations = (#MergeAttributeUseAnnotations & {
				layers: [for layer in [base, ref] for k, v in layer if k == "annotations" {
					// TODO(cue-fix): under the old semantics the embedding below closed the
					// enclosing struct when the comprehension fired; it no longer does.
					v...
				}]
			}).value
			if len(mergedAnnotations) > 0 || base.annotations != _|_ {
				annotations: mergedAnnotations...
			}
		}
		if ref.note != _|_ {
			note: ref.note...
		}
		if ref.note == _|_ && base.note != _|_ {
			note: base.note...
		}
		if ref.examples != _|_ {
			examples: ref.examples...
		}
		if ref.examples == _|_ && base.examples != _|_ {
			examples: base.examples...
		}
		examples?: (#TypedAttributeExamples & {kind: base.type}).value
	}
}

// Resolve group edges before applying ordered direct attribute overlays.
_declaredGroupIDs: [for id, _ in registry.attribute_groups {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	id...
}]
_externalGroups: {
	for provider in _groupProviders if !list.Contains(_declaredGroupIDs, provider.group) {
		(provider.group): {
			exclusions: []
			rows: [
				for attrKey, binding in provider.attributes {
					// TODO(cue-fix): under the old semantics the embedding below closed the
					// enclosing struct when the comprehension fired; it no longer does.
					(#ExpandedGroupAttribute & {
						ref: attrKey...
						requirement_level: binding.requirement_level...
						provider_base: binding...
					})...
				},
			]
		}
	}
}
_availableGroupIDs: list.Concat([_declaredGroupIDs, [for id, _ in _externalGroups {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	id...
}]])
#IsExcluded: {
	input: {...}
	value: len([for field, annotation in input if field == "annotations"
	for key, setting in annotation if key == "dependency_resolution"
	if setting.exclude {true}]) > 0
}

// Validate authored renames once against definitions of the same kind. An
// excluded local target still shadows an external target. An excluded source
// can use an excluded local definition, but external exports must be visible.
#RenameTarget: {
	kind:     "Attribute" | "Metric" | "Metric refinement"
	id:       string
	source:   {...}
	local:    {...}
	external: {...}
	result: {
		for field, deprecation in source if field == "deprecated" {
			if deprecation.reason == "renamed" {
				let target = deprecation.renamed_to
				if target == id {
					error("\(kind) \(id) is renamed to itself")
				}
				if target != id {
					let localTargets = [for key, candidate in local if key == target {
						// TODO(cue-fix): under the old semantics the embedding below closed the
						// enclosing struct when the comprehension fired; it no longer does.
						candidate...
					}]
					if len(localTargets) > 0 {
						if (#IsExcluded & {
							input: localTargets[0]...
						}).value && !(#IsExcluded & {
							input: source...
						}).value {
							error("\(kind) \(target) is excluded from dependency resolution but is used in \(id)")
						}
					}
					if len(localTargets) == 0 {
						let externalTargets = [for key, candidate in external if key == target
						if !(#IsExcluded & {
							input: candidate...
						}).value {
							// TODO(cue-fix): under the old semantics the embedding below closed the
							// enclosing struct when the comprehension fired; it no longer does.
							key...
						}]
						if len(externalTargets) == 0 {
							error("\(kind) \(id) is renamed to \(target), but no \(strings.ToLower(kind)) \(target) is defined")
						}
					}
				}
			}
		}
	}
}

// Only already loaded, owner-qualified dependency symbols participate in
// fallback. Do not infer a replacement from a dependency URL or use-site
// binding when the provider definition was not observed.
_renameExternalMetrics: {
	for _, row in _effectiveImportedMetrics {
		(row.name): row.metric...
	}
	for name, entry in _mixedRelayMetrics {
		(name): entry.row.payload...
	}
}

#EntryTargets: {
	entries: #SpanGroupEntries
	value: [for entry in entries for field, target in entry if field == "ref_group" {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		target...
	}]
}

#ExpandEntries: {
	consumer:     string
	public:       bool
	selfExcluded: bool
	entries:      #SpanGroupEntries
	available:    {...}
	clearLegacyNotes: [string]: true
	let clearKeys = [for key, _ in clearLegacyNotes {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		key...
	}]
	_ready: [for id, _ in available {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		id...
	}]
	let rawEntries = entries
	_children: [
		for target in (#EntryTargets & {
			entries: rawEntries...
		}).value {
			if !list.Contains(_availableGroupIDs, target) {
				error("unresolved attribute group \(target) included by \(consumer)")
			}
			if list.Contains(_availableGroupIDs, target) {
				if !list.Contains(_ready, target) {
					error("attribute group cycle or more than seven inclusion edges: \(consumer) -> \(target)")
				}
				if list.Contains(_ready, target) {
					refs: available[target].rows...
					origins: available[target].exclusions...
				}
			}
		},
	]

	_inherited: [for child in _children for ref in child.refs {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		ref...
	}]
	_authoredRefs: [for entry in entries if entry.ref != _|_ {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		entry...
	}]
	_inline: [for entry in _authoredRefs {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		entry...
		if list.Contains(clearKeys, entry.ref) {
			if entry.note == _|_ {
				error("V1 helper note clear requires an explicitly empty authored note: \(consumer)/\(entry.ref)")
			}
			if entry.note != _|_ && entry.note != "" {
				error("V1 helper note clear cannot discard a nonempty authored note: \(consumer)/\(entry.ref)")
			}
			legacy_note_clear: {
				owner: consumer...
			}
		}
	}]
	_exclusions: [
		if selfExcluded {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			consumer...
		},
		for child in _children for origin in child.origins {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			origin...
		},
	]
	_keys: [for ref in _inherited {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		ref.ref...
	}]
	let allRefs = [for ref in _inherited {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		ref...
	}, for ref in _inline {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		ref...
	}]
	result: {
		for key in clearKeys {
			if len([for entry in _authoredRefs if entry.ref == key {true}]) != 1 {
				error("V1 helper note clear requires exactly one authored ref: \(consumer)/\(key)")
			}
		}
		if public && !selfExcluded && len(_exclusions) > 0 {
			error("excluded attribute group \(_exclusions[0]) cannot be used in \(consumer)")
		}
		if !list.UniqueItems(_keys) {
			error("duplicate attributes from included groups in \(consumer)")
		}
		exclusions: _exclusions
		rows: [
			for k, _ in {for ref in allRefs {(ref.ref): true}} {
				let patches = [for ref in allRefs if ref.ref == k {
					// TODO(cue-fix): under the old semantics the embedding below closed the
					// enclosing struct when the comprehension fired; it no longer does.
					ref...
				}]

				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				(#ExpandedGroupAttribute & {
					ref: k...
					for field, _ in {for patch in patches for field, _ in patch if !list.Contains(["ref", "annotations", "note", "legacy_note_clear"], field) {(field): true}} {
						let values = [for patch in patches for k, val in patch if k == field {
							// TODO(cue-fix): under the old semantics the embedding below closed the
							// enclosing struct when the comprehension fired; it no longer does.
							val...
						}]

						(field): values[len(values)-1]...
					}

					// Presence participates in the fold; absence is no
					// operation. The selected note and its provenance
					// must come from the same last writer.
					let notes = [for patch in patches for field, _ in patch if field == "note" {
						// TODO(cue-fix): under the old semantics the embedding below closed the
						// enclosing struct when the comprehension fired; it no longer does.
						patch...
					}]
					if len(notes) > 0 {
						let selected = notes[len(notes)-1]

						note: selected.note...
						for field, origin in selected if field == "legacy_note_clear" {
							(field): origin...
						}
					}
					let authoredAnnotations = [for patch in patches for field, val in patch if field == "annotations" {
						// TODO(cue-fix): under the old semantics the embedding below closed the
						// enclosing struct when the comprehension fired; it no longer does.
						val...
					}]

					// Avoid evaluating the leaf merge on the annotation-free path.
					if len(authoredAnnotations) > 0 {
						let mergedAnnotations = (#MergeAttributeUseAnnotations & {
							layers: authoredAnnotations
						}).value
						if len(mergedAnnotations) > 0 {
							annotations: mergedAnnotations...
						}
					}
				})...
			},
		]
	}
}

// Upgrade only when opening a new slot. Refining an existing slot
// overlays requirements and authored fields without selecting a new base.
#SelectGroupBase: {
	groupKey: string
	input:    #ResolvedAttributeUse
	value:    #ResolvedAttributeUse
	if len(groupUpgrades) == 0 {
		value: input...
	}
	for upgrade in groupUpgrades {
		let source = input.provenance.source & upgrade.original.schema_url
		let originalVisible = list.Contains([for key, row in upgrade.original.attributes if row.visible {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			key...
		}], groupKey)
		let selectedVisible = list.Contains([for key, row in upgrade.selected.attributes if row.visible {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			key...
		}], groupKey)
		if !originalVisible || !selectedVisible {
			value: error("group member \(groupKey) missing or excluded in original or selected dependency schema")
		}
		if source != "" && originalVisible && selectedVisible {
			value: (#RebindMetricAttribute & {
				key: groupKey...
				use: input...
				original: upgrade.original...
				selected: upgrade.selected...
			}).value...
		}
	}
}

#BindGroupUse: {
	references:       [...#ExpandedGroupAttribute]
	consumer:         string
	preserveSampling: *false | bool
	value: {
		for item in references {
			let attrKey = item.ref
			(attrKey): {
				if item.provider_base != _|_ {
					let base = (#SelectGroupBase & {
						groupKey: attrKey...
						input: item.provider_base...
					}).value

					// TODO(cue-fix): under the old semantics the embedding below closed the
					// enclosing struct when the comprehension fired; it no longer does.
					(#OverlayAttributeUse & {
						original: base...
						patch: {for field, val in item if field != "sampling_relevant" || preserveSampling {
							(field): val...
						}}
					}).value...
				}
				if item.provider_base == _|_ && !list.Contains(_declaredAttributeKeys, attrKey) {
					error("unresolved attribute \(attrKey) used in \(consumer)")
				}
				if item.provider_base == _|_ && list.Contains(_declaredAttributeKeys, attrKey) {
					let isClear = len([for key, _ in item if key == "legacy_note_clear" {
						// TODO(cue-fix): under the old semantics the embedding below closed the
						// enclosing struct when the comprehension fired; it no longer does.
						key...
					}]) > 0
					let binding = #Reference & {
						requirement_level: (*"recommended" | #Requirement)...
						for field, val in item if field != "ref" && field != "sampling_relevant" && field != "legacy_note_clear" {
							(field): val...
						}
					}

					// Snapshot the already typed base before binding it again for
					// each use of a shared group. This retains exact CUE values.
					let sourceBase = json.Unmarshal(json.Marshal(_effectiveAttributes[attrKey]))
					let resolved = (#ResolveAttribute & {
						base: sourceBase
						key: attrKey...
						ref: binding...
					}).value
					for field, val in resolved if field != "note" || !isClear {
						(field): val...
					}
					if preserveSampling {for field, val in item if field == "sampling_relevant" {
						(field): val...
					}}
				}
			}
		}
	}
}

// Each pass admits only groups whose direct references were ready in the
// previous pass. The bounded local lane never expands cyclic definitions.
_legacyHelperSampling: {
	for field, tags in registry if field == "legacy_helper_sampling" {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		tags...
	}
}
_legacyHelperSamplingChecks: {
	for groupID, tags in _legacyHelperSampling {
		(groupID): {
			isHelper: (registry.attribute_groups[groupID].retain_legacy_catalog & true)...
			let refs = [for item in registry.attribute_groups[groupID].attributes
			for field, key in item if field == "ref" {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				key...
			}]
			keys: {for key, _ in tags {(key): true & list.Contains(refs, key)}}
		}
	}
}
_legacyHelperAuthoredNoteClears: {
	for field, clear in registry if field == "legacy_authored_note_clears"
	for lane, value in clear if lane == "helper" {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		value...
	}
}

_legacyMetricAuthoredNoteClears: {
	for field, clear in registry if field == "legacy_authored_note_clears"
	for lane, value in clear if lane == "metric" {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		value...
	}
}
#GroupPass: {
	previous: {...}
	_ready: [for id, _ in previous {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		id...
	}]
	value: {
		for groupID, expanded in previous {
			(groupID): expanded...
		}
		for groupID, group in registry.attribute_groups if !list.Contains(_ready, groupID) {
			let wanted = (#EntryTargets & {
				entries: group.attributes...
			}).value
			if len([for target in wanted if !list.Contains(_ready, target) {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				target...
			}]) == 0 {
				(groupID): (#ExpandEntries & {
					consumer: groupID...
					public:   group.visibility == "public"
					selfExcluded: (#IsExcluded & {
						input: group...
					}).value...
					entries: [for item in group.attributes {
						// TODO(cue-fix): under the old semantics the embedding below closed the
						// enclosing struct when the comprehension fired; it no longer does.
						item...
						if _legacyHelperSampling[groupID] != _|_ {
							for field, key in item if field == "ref"
							for k, flag in _legacyHelperSampling[groupID] if key == k {
								sampling_relevant: flag...
							}
						}
					}]
					available: previous...
					for owner, val in _legacyHelperAuthoredNoteClears if owner == groupID {clearLegacyNotes: val}
				}).result...
			}
		}
	}
}
_localGroupPasses: {
	"0": _externalGroups
	for i in list.Range(1, _localGroupDepth, 1) {
		("\(i)"): (#GroupPass & {
			previous: _localGroupPasses["\(i-1)"]...
		}).value...
	}
}
// Scope this CUE-only resolver to seven edges until larger registries have a
// qualified expansion strategy. The bound includes the consumer's own edge.
_localGroupDepth: {
	if len(_declaredGroupIDs) < 7 {len(_declaredGroupIDs) + 1}
	if len(_declaredGroupIDs) >= 7 {8}
}
_groupsForInclusion: _localGroupPasses["\(_localGroupDepth-1)"]

_semanticAttributeGroups: {
	for groupID, group in registry.attribute_groups {
		let expansion = (#ExpandEntries & {
			consumer: groupID...
			public:   group.visibility == "public"
			selfExcluded: (#IsExcluded & {
				input: group...
			}).value...
			entries: group.attributes...
			available: _groupsForInclusion...
			for owner, val in _legacyHelperAuthoredNoteClears if owner == groupID {clearLegacyNotes: val}
		}).result
		(groupID): {
			declaration: group...
			exclusions: expansion.exclusions...
			if registry.legacy_helper_replace_attribute_annotations[groupID] == _|_ {
				attributes: (#BindGroupUse & {
					references: expansion.rows...
					consumer: groupID...
				}).value...
			}
			if registry.legacy_helper_replace_attribute_annotations[groupID] != _|_ {
				if group.visibility != "internal" || group.retain_legacy_catalog == _|_ {
					error("V1 annotation replacement requires a private local helper: \(groupID)")
				}
				let authored = registry.legacy_helper_replace_attribute_annotations[groupID]
				let bound = (#BindGroupUse & {
					references: expansion.rows...
					consumer: groupID...
				}).value

				attributes: (#ApplyLegacyBindingAnnotations & {
					original: bound...
					replacements: authored...
				}).value...
			}
		}
	}
}

#BindLegacyMetricAnnotations: {
	name:        string
	declaration: #Metric
	let authored = declaration.legacy_replace_attribute_annotations
	let bound = {
		if declaration.attribute_entries != _|_ {
			let expansion = (#ExpandEntries & {
				consumer: "metric.\(name)"
				available: _groupsForInclusion...
				public:    true
				selfExcluded: (#IsExcluded & {
					input: declaration...
				}).value...
				entries: declaration.attribute_entries...
			}).result

			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			(#BindGroupUse & {
				references: expansion.rows...
				consumer: name...
			}).value...
		}
		for attrKey, binding in declaration.attributes {
			(attrKey): (#ResolveAttribute & {
				base: _effectiveAttributes[attrKey]...
				key: attrKey...
				ref: binding...
			}).value...
		}
	}
	if declaration.attribute_entries != _|_ {
		let targets = (#EntryTargets & {
			entries: declaration.attribute_entries...
		}).value
		if len(targets) > 0 {
			if len(targets) != 1 || registry.legacy_helper_replace_attribute_annotations[targets[0]] == _|_ {
				error("V1 annotation replacement may include only one annotated private helper")
			}
		}
	}
	value: (#ApplyLegacyBindingAnnotations & {original: bound, replacements: authored}).value
}

// Freeze only V1 opted-in bindings. Ordinary V2 references still use the
// same deep merge and old generic binders without these constraints.
#ApplyLegacyBindingAnnotations: {
	original: {...}
	replacements: [string]: #AttributeUseAnnotations
	for key, _ in replacements if original[key] == _|_ || !list.Contains(_declaredAttributeKeys, key) {
		error("V1 annotation replacement requires a bound local reference: \(key)")
	}
	let overlays = {
		for key, row in original {
			(key): {
				for field, v in row if field != "annotations" || replacements[key] == _|_ {
					(field): v...
				}
				if replacements[key] != _|_ {
					if len(replacements[key]) > 0 {
						annotations: replacements[key]...
					}
				}
			}
		}
	}
	value: json.Unmarshal(json.Marshal(overlays))
}

// Both V1 staging paths consume the same authored note state. The ordinary
// metric map is lifted to direct entries only for a verified source overlay.
#BindLegacyMetricNoteClears: {
	name:        string
	declaration: #Metric
	clears: [string]: true
	entries: #GroupEntries
	if declaration.attribute_entries != _|_ {
		entries: declaration.attribute_entries...
	}
	if declaration.attribute_entries == _|_ {
		entries: [for key, binding in declaration.attributes {
			ref: key...
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			binding...
		}]
	}
	if declaration.legacy_replace_attribute_annotations != _|_ {
		error("V1 direct metric note clears cannot combine annotation replacement: \(name)")
	}
	let NoteEntries = entries
	let expansion = (#ExpandEntries & {
		consumer:         "metric.\(name)"
		available:        _groupsForInclusion
		public:           true
		selfExcluded:     (#IsExcluded & {input: declaration}).value
		entries:          NoteEntries
		clearLegacyNotes: clears
	}).result
	value: (#BindGroupUse & {references: expansion.rows, consumer: name}).value
}
_semanticMetrics: {
	for name, entry in _mixedRelayMetrics {
		(name): {
			json.Unmarshal(json.Marshal(entry.row.payload))
			provenance: {
				source: entry.binding.selected_owner...
			}
		}
	}
	for provider in _effectiveImportedMetrics {
		(provider.name): {
			name: provider.name...
			if _pinnedMetricUsesDependencyKernel {
				provenance: {
					source: _pinnedMetricSymbolBindings[provider.name].selected_owner...
				}
			}
			if !_pinnedMetricUsesDependencyKernel {
				provenance: {
					source: provider.origin...
				}
			}
			requirement_level: (*"recommended" | #SignalRequirement)...
			for k, v in provider.metric if k != "entity_associations" {
				(k): v...
			}
			for k, refs in provider.metric if k == "entity_associations" {
				entity_associations: [for ref in refs {
					// TODO(cue-fix): under the old semantics the embedding below closed the
					// enclosing struct when the comprehension fired; it no longer does.
					(#ProjectBoundAssociation & {
						input: ref...
					}).value...
				}]
			}
		}
	}
	for metricName, metric in registry.metrics {
		(metricName): {
			name: metricName...
			instrument: metric.instrument...
			unit: metric.unit...
			stability: metric.stability...
			brief: metric.brief...
			for k, v in metric if k == "note" {
				(k): v...
			}
			for k, v in metric if k == "deprecated" || k == "annotations" {
				(k): v...
			}
			for k, refs in metric if k == "entity_associations" {
				entity_associations: (#ResolveAssociations & {
					input: refs...
				}).value...
			}
			if metric.requirement_level != _|_ {
				requirement_level: metric.requirement_level...
			}
			if metric.requirement_level == _|_ {
				requirement_level: "recommended"
			}
			let clearOverlay = _legacyMetricAuthoredNoteClears[metricName]
			if clearOverlay != _|_ {
				attributes: (#BindLegacyMetricNoteClears & {
					name: metricName...
					declaration: metric...
					clears: clearOverlay...
				}).value...
			}
			if clearOverlay == _|_ && metric.legacy_replace_attribute_annotations == _|_ {
				if metric.attribute_entries != _|_ {
					let expansion = (#ExpandEntries & {
						consumer: "metric.\(metricName)"
						available: _groupsForInclusion...
						public:    true
						selfExcluded: (#IsExcluded & {
							input: metric...
						}).value...
						entries: metric.attribute_entries...
					}).result

					attributes: (#BindGroupUse & {
						references: expansion.rows...
						consumer: metricName...
					}).value...
				}
				attributes: {
					for attributeKey, use in metric.attributes {
						(attributeKey): (#ResolveAttribute & {
							base: _effectiveAttributes[attributeKey]...
							key: attributeKey...
							ref: use...
						}).value...
					}
				}
			}
			if clearOverlay == _|_ && metric.legacy_replace_attribute_annotations != _|_ {
				attributes: (#BindLegacyMetricAnnotations & {
					name: metricName...
					declaration: metric...
				}).value...
			}
		}
	}
}

// Refine the existing attribute slot, not the canonical definition. A ref
// introduces a new slot only when the key is absent from the parent.
#OverlayAttributeUse: {
	original: {...}
	patch:    #ExpandedGroupAttribute
	let isClear = len([for key, _ in patch if key == "legacy_note_clear" {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		key...
	}]) > 0
	value: {
		if isClear && patch.provider_base != _|_ {
			error("V1 helper note clears cannot target externally provided attribute slots")
		}
		for field, val in original if !list.Contains([for key, _ in patch {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			key...
		}], field) {
			(field): val...
		}
		for field, val in patch if !list.Contains(["ref", "provider_base", "annotations", "legacy_note_clear"], field) {
			if field != "note" || !isClear {
				(field): val...
			}
		}
		if patch.annotations != _|_ {
			let mergedAnnotations = (#MergeAttributeUseAnnotations & {
				layers: [for layer in [original, patch] for k, v in layer if k == "annotations" {
					// TODO(cue-fix): under the old semantics the embedding below closed the
					// enclosing struct when the comprehension fired; it no longer does.
					v...
				}]
			}).value
			if len(mergedAnnotations) > 0 || original.annotations != _|_ {
				annotations: mergedAnnotations...
			}
		}
		examples?: (#TypedAttributeExamples & {kind: original.type}).value
	}
}
#RefineSignalAttributes: {
	parent:           {...}
	instructions:     #SpanRefinementEntries
	consumer:         string
	excluded:         bool
	localGroupsOnly:  *false | bool
	preserveSampling: *false | bool
	// Partition before checking: an unref cannot be used to order-dependent
	// remove and then re-add a slot through another entry or through a group.
	_remove: [for item in instructions for key, val in item if key == "unref" {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		val...
	}]
	_removeUnique: list.UniqueItems(_remove)
	let context = consumer
	let ownExcluded = excluded
	let wantSampling = preserveSampling
	_expandedPatches: (#ExpandEntries & {
		consumer:     context
		public:       true
		selfExcluded: ownExcluded
		available:    _groupsForInclusion
		entries: [for item in instructions if item.unref == _|_ {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			item...
		}]
	}).result.rows
	_patches: [for item in _expandedPatches {
		for field, val in item if field != "sampling_relevant" || preserveSampling {
			(field): val...
		}
	}]
	_inheritedKeys: [for key, _ in parent {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		key...
	}]
	_patchKeys: [for patch in _patches {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		patch.ref...
	}]
	// NOTE(cue-fix): the __reclose wrapper below may not be needed: it only closes
	// the struct if one of the spread values in it is a closed struct.
	value: __reclose({
		if localGroupsOnly {
			let externalIDs = [for id, _ in _externalGroups {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				id...
			}]
			for id in (#EntryTargets & {
				entries: [for item in instructions if item.unref == _|_ {
					// TODO(cue-fix): under the old semantics the embedding below closed the
					// enclosing struct when the comprehension fired; it no longer does.
					item...
				}]
			}).value
			if list.Contains(externalIDs, id) {
				error("external group \(id) is not supported in \(context)")
			}
			for patch in _patches if patch.provider_base != _|_ {
				error("external group attribute \(patch.ref) is not supported in \(context)")
			}
		}
		if !_removeUnique {error("duplicate unref in \(context)")}
		for key in _remove {
			if list.Contains(_patchKeys, key) {
				error("unref \(key) is also included by a ref or ref_group in \(context)")
			}
			if !list.Contains(_inheritedKeys, key) {
				error("unref \(key) is not inherited in \(context)")
			}
			if list.Contains(_inheritedKeys, key) && parent[key].requirement_level == "required" {
				error("unref \(key) is required by the parent of \(context)")
			}
		}
		for key, existing in parent if !list.Contains(_remove, key) && !list.Contains(_patchKeys, key) {
			(key): existing...
		}
		for item in _patches if list.Contains(_inheritedKeys, item.ref) && !list.Contains(_remove, item.ref) {
			(item.ref): (#OverlayAttributeUse & {
				original: parent[item.ref]...
				patch: item...
			}).value...
		}

		(#BindGroupUse & {
			consumer: context
			references: [for item in _patches if !list.Contains(_inheritedKeys, item.ref) {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				item...
			}]
			preserveSampling: wantSampling
		}).value...
	})
}

_localMetricNames: [for name, _ in registry.metrics {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	name...
}]
_metricRefinementIDs: [
	for sourceID, _ in registry.metric_refinements {strings.TrimPrefix(sourceID, "metric.")},
] & list.UniqueItems()
_metricRefinementInputs: {
	for raw, decl in registry.metric_refinements {
		let id = strings.TrimPrefix(raw, "metric.")
		let stripped = strings.TrimPrefix(decl.ref, "metric.")
		(id): {
			sourceID: raw...
			declaration: decl...
			parent: {
				if list.Contains(_localMetricNames, decl.ref) {
					// TODO(cue-fix): under the old semantics the embedding below closed the
					// enclosing struct when the comprehension fired; it no longer does.
					decl.ref...
				}
				if !list.Contains(_localMetricNames, decl.ref) {
					if list.Contains(_localMetricNames, stripped) {stripped}
					if !list.Contains(_localMetricNames, stripped) {
						if list.Contains(_metricRefinementIDs, decl.ref) {
							// TODO(cue-fix): under the old semantics the embedding below closed the
							// enclosing struct when the comprehension fired; it no longer does.
							decl.ref...
						}
						if !list.Contains(_metricRefinementIDs, decl.ref) {stripped}
					}
				}
			}
		}
	}
}
#MetricRefinementInput: {
	sourceID:    string
	parent:      string
	declaration: #MetricRefinement
}
#ApplyMetricRefinement: {
	entry: #MetricRefinementInput
	id:    string
	snapshot: {
		resolved:             #ResolvedMetric
		explicit_requirement: {requirement_level?: #SignalRequirement}
	}
	let decl = entry.declaration
	let parentMetric = snapshot.resolved
	let refinementExcluded = (#IsExcluded & {input: decl}).value

	// NOTE(cue-fix): the __reclose wrapper below may not be needed: it only closes
	// the struct if one of the spread values in it is a closed struct.
	value: __reclose({
		if (#IsExcluded & {
			input: parentMetric...
		}).value && !refinementExcluded {
			error("excluded metric \(entry.parent) cannot be refined by \(entry.sourceID)")
		}

		entry...
		explicit_requirement: snapshot.explicit_requirement
		resolved: {
			for field, val in parentMetric
			if field != "attributes" && field != "annotations" && !list.Contains([for k, _ in decl {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				k...
			}], field) {
				(field): val...
			}
			for field, val in decl if list.Contains(["brief", "note", "stability", "deprecated"], field) {
				(field): val...
			}
			for field, val in decl if field == "entity_associations" {
				entity_associations: (#ResolveAssociations & {
					input: val...
				}).value...
			}
			_mergedAnnotations: (#MergeTypedPolicyAnnotations & {parent: parentMetric, child: decl, metric: true}).value
			if len(_mergedAnnotations) > 0 {
				annotations: _mergedAnnotations...
			}
			attributes: (#RefineSignalAttributes & {
				parent:       parentMetric.attributes
				instructions: decl.attributes
				consumer:     "metric.\(id)"
				excluded:     refinementExcluded
			}).value
		}
	})
}

_metricBaseRefinements: {
	for refinementID, candidate in _metricRefinementInputs if list.Contains(_localMetricNames, candidate.parent) {
		(refinementID): (#ApplyMetricRefinement & {
			id: refinementID...
			entry: candidate...
			snapshot: {
				resolved: _semanticMetrics[candidate.parent]...
				explicit_requirement: _metricSourceRequirements[candidate.parent]...
			}
		}).value...
	}
}
_metricBaseRefinementIDs: [for id, _ in _metricBaseRefinements {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	id...
}]
_semanticMetricRefinements: {
	for refinementID, candidate in _metricRefinementInputs {
		(refinementID): {
			if refinementID == "" || list.Contains([for name, _ in _semanticMetrics {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				name...
			}], refinementID) {
				error("invalid or conflicting metric refinement id \(candidate.sourceID)")
			}
			if list.Contains(_metricBaseRefinementIDs, refinementID) {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				_metricBaseRefinements[refinementID]...
			}
			if !list.Contains(_metricBaseRefinementIDs, refinementID) {
				if list.Contains(_metricBaseRefinementIDs, candidate.parent) {
					let base = _metricBaseRefinements[candidate.parent]

					// TODO(cue-fix): under the old semantics the embedding below closed the
					// enclosing struct when the comprehension fired; it no longer does.
					(#ApplyMetricRefinement & {
						id: refinementID...
						entry: candidate...
						snapshot: {
							resolved: base.resolved...
							explicit_requirement: base.explicit_requirement...
						}
					}).value...
				}
				if !list.Contains(_metricBaseRefinementIDs, candidate.parent) {
					if list.Contains(_metricRefinementIDs, candidate.parent) {
						error("metric refinement \(candidate.sourceID) has a cycle or exceeds two refinement levels via \(candidate.declaration.ref)")
					}
					if !list.Contains(_metricRefinementIDs, candidate.parent) {
						error("metric refinement \(candidate.sourceID) requires a local metric parent: \(candidate.declaration.ref)")
					}
				}
			}
		}
	}
}

#ResolveSpanLink: {
	input:    #SpanLink
	consumer: string
	let occurrences = [for field, entries in input if field == "attributes" for entry in entries {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		entry...
	}]
	let keys = [for entry in occurrences {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		entry.ref...
	}]
	value: #ResolvedSpanLink & {
		if !list.Contains(_localSpanTypes, input.ref) {
			error("span '\(input.ref)' (linked by \(consumer)) not found among local span definitions")
		}
		if !list.UniqueItems(keys) {
			error("duplicate attribute ref on span '\(consumer)' link to '\(input.ref)'")
		}
		for field, val in input if field != "attributes" {
			(field): val...
		}
		attributes: [
			for use in occurrences {
				key: use.ref...
				if !list.Contains(_declaredAttributeKeys, use.ref) {
					error("unresolved link attribute \(use.ref) on span \(consumer)")
				}
				if list.Contains(_declaredAttributeKeys, use.ref) {
					// TODO(cue-fix): under the old semantics the embedding below closed the
					// enclosing struct when the comprehension fired; it no longer does.
					(#ResolveAttribute & {
						base: _effectiveAttributes[use.ref]...
						key: use.ref...
						ref: (#Reference & {
							requirement_level: (*"recommended" | #Requirement)...
							for field, val in use if field != "ref" {
								(field): val...
							}
						})...
					}).value...
				}
			}
		]
	}
}

_semanticSpans: {
	for spanType, span in registry.spans {
		(spanType): {
			type: spanType...
			for k, v in span if !list.Contains(["name", "attributes", "attribute_entries", "links", "requirement_level", "entity_associations", "legacy_binding_stability"], k) {
				(k): v...
			}
			requirement_level: (*"recommended" | #SignalRequirement)...
			for k, v in span if k == "requirement_level" {
				(k): v...
			}
			for k, refs in span if k == "entity_associations" {
				entity_associations: (#ResolveAssociations & {
					input: refs...
				}).value...
			}
			let initialBindings = {
				if span.attribute_entries != _|_ {
					let expansion = (#ExpandEntries & {
						consumer: "span.\(spanType)"
						available: _groupsForInclusion...
						public:    true
						selfExcluded: (#IsExcluded & {
							input: span...
						}).value...
						entries: span.attribute_entries...
					}).result

					// Materialize typed expansion rows before binding so repeated
					// parent/refinement reads do not re-expand each origin.
					let rows = json.Unmarshal(json.Marshal(expansion.rows))

					// TODO(cue-fix): under the old semantics the embedding below closed the
					// enclosing struct when the comprehension fired; it no longer does.
					(#BindGroupUse & {
						references: rows
						consumer:         spanType...
						preserveSampling: true
					}).value...
				}
				for attributeKey, use in span.attributes {
					(attributeKey): {
						(#ResolveAttribute & {
							base: _effectiveAttributes[attributeKey]...
							key: attributeKey...
							ref: {for k, v in use if k != "sampling_relevant" {
								(k): v...
							}}
						}).value...
						for k, v in use if k == "sampling_relevant" {
							(k): v...
						}
					}
				}
			}
			let stabilityOverrides = {for k, values in span if k == "legacy_binding_stability" {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				values...
			}}
			let bound = {
				if len(stabilityOverrides) == 0 {initialBindings}
				if len(stabilityOverrides) > 0 {
					for key, item in initialBindings {
						(key): {
							for field, value in item if field != "stability" || stabilityOverrides[key] == _|_ {
								(field): value...
							}
							if stabilityOverrides[key] != _|_ {
								stability: stabilityOverrides[key]...
							}
						}
					}
					for attrKey, _ in stabilityOverrides if initialBindings[attrKey] == _|_ {
						error("V1 span stability override for unresolved binding \(attrKey)")
					}
				}
			}
			for field, authoredLinks in span if field == "links" && len(authoredLinks) > 0 {
				links: [for link in authoredLinks {
					// TODO(cue-fix): under the old semantics the embedding below closed the
					// enclosing struct when the comprehension fired; it no longer does.
					(#ResolveSpanLink & {
						input: link...
						consumer: spanType...
					}).value...
				}]
			}
			attributes: bound
			name: (#SpanNameBindings & {
				name: (#ResolveSpanName & {
					authored: span.name...
				}).value...
				bindings: bound
				consumer: spanType...
			}).value...
		}
	}
}

// These sets are intentionally asymmetric. A replacement for a base
// event must itself be a base; a refinement can name either kind.
_localEventNames: [for name, _ in registry.events {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	name...
}]
_localEventRefinementIDs: [for id, _ in registry.event_refinements {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	id...
}]
#AuthoredEventDeprecation: {
	id:      string
	targets: [...string]
	input:   #V2Deprecation
	value:   input
	if input.reason == "renamed" {
		value: {
			renamed_to: (!=id & or(targets))...
		}
	}
}

// Wildcard selection sees base events only. Named refinement parents use
// their own exact lookup lane and cannot be supplied as wildcard candidates.
_eventSelectorPins: [for field, pin in registry if field == "event_selectors" {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	pin...
}]
_eventImportCatalogs: [for field, catalog in dependencyInputs if field == "eventImportCatalog" {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	catalog...
}]
_usesEventSelectors: len(_eventSelectorPins)+len(_eventImportCatalogs) > 0
_eventSelectorURLs: [for pin in _eventSelectorPins {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	pin.provider_schema_url...
}]
_eventSelectorPatterns: list.Concat([_mixedRelayEventPatterns, for pin in _eventSelectorPins {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	pin.patterns...
}])
_eventSelectorNames: list.SortStrings([
	for name in _mixedRelayEventNames {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		name...
	},
	for catalog in _eventImportCatalogs for name, row in catalog.events
	if !(#IsExcluded & {
		input: row.resolved...
	}).value {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		name...
	},
])
eventSelectorInput: {patterns: _eventSelectorPatterns, names: _eventSelectorNames}
_eventGlobMatches:  [...[...string]]
if len(_eventSelectorPatterns) == 0 {_eventGlobMatches: []}
unmatchedEventSelectors: [
	for i, pattern in _eventSelectorPatterns if len(_eventGlobMatches[i]) == 0 {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		pattern...
	},
]
_eventNamesSelected: {
	for row in _eventGlobMatches for name in row {(name): true}
}
_eventImportChecks: {
	if _usesEventSelectors {
		onePinnedCatalog: 1 & len(_eventSelectorPins) & len(_eventImportCatalogs)
		let catalog = _eventImportCatalogs[0]
		provider:   catalog.schema_url & _eventSelectorURLs[0]
		direct:     _directDependencyURLs & [provider]
		matchCount: len(_eventGlobMatches) & len(_eventSelectorPatterns)
		matches: [for name, _ in _eventNamesSelected {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			(true & list.Contains(_eventSelectorNames, name))...
		}]
		// This lane permits one local child of a selected base, without
		// extending wildcard visibility to named or unselected parents.
		refinementCount: <=1 & len(_localEventRefinementIDs)
		refinements: {
			for id, decl in registry.event_refinements {
				(id): {
					let selected = [for name, _ in _eventNamesSelected {
						// TODO(cue-fix): under the old semantics the embedding below closed the
						// enclosing struct when the comprehension fired; it no longer does.
						name...
					}]
					selectedParent: true & list.Contains(selected, decl.ref)
					noIDCollision:  false & list.Contains(list.Concat([_localEventNames, selected]), id)
					allowedFields: [for field, _ in decl {
						// TODO(cue-fix): under the old semantics the embedding below closed the
						// enclosing struct when the comprehension fired; it no longer does.
						(field & ("ref" | "note" | "attributes"))...
					}]
					for field, value in decl if field == "note" {
						nonemptyNote: value & !=""
					}
					for field, removals in decl if field == "attributes" {
						bindingRemovals: (removals & [...#AttributeRemoval]) | error("bindingRemovals: wildcard event refinements permit only attribute removals")
					}
				}
			}
		}
		noLocalDuplicates: [for name, _ in _eventNamesSelected {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			(false & list.Contains(_localEventNames, name))...
		}]
		noOtherDependencyMode: 0 & len(list.Concat([_providerInputs, _expectedMetricProviders, _metricProviderInputs,
			[for field, value in registry if list.Contains(["metric_selectors", "group_dependency",
				"group_attribute_upgrade", "metric_attribute_upgrade", "event_parent", "event_refinement_parent"], field) {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				value...
			}]]))
		bindings: {
			for name, row in catalog.events {
				(name): {
					order: (row.binding_order & list.SortStrings([for key, _ in row.resolved.attributes {
						// TODO(cue-fix): under the old semantics the embedding below closed the
						// enclosing struct when the comprehension fired; it no longer does.
						key...
					}]))...
					sources: [for _, attr in row.resolved.attributes {
						// TODO(cue-fix): under the old semantics the embedding below closed the
						// enclosing struct when the comprehension fired; it no longer does.
						(attr.provenance.source & provider)...
					}]
					requirement: row.resolved.requirement_level...
					let provided = [for field, value in row.explicit_requirement if field == "requirement_level" {
						// TODO(cue-fix): under the old semantics the embedding below closed the
						// enclosing struct when the comprehension fired; it no longer does.
						value...
					}]
					if len(provided) == 0 {requirement: "recommended"}
					for requirementValue in provided {
						requirement: requirementValue...
					}
				}
			}
		}
	}
}
_eventImportGraph: {
	if _usesEventSelectors && len(json.Marshal(_eventImportChecks)) > 0 {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		(#SelectDependencyGraph & {
			input: {
				direct: _eventSelectorURLs...
				if publication != _|_ {root_schema_url: publication.schema_url}
				packages: (_eventSelectorURLs[0]): {direct: [], wire_closure: []}
			}
		}).output...
	}
}
_eventImportBindings: {
	if _usesEventSelectors && len(json.Marshal(_eventImportChecks)) > 0 {
		let owner = _eventSelectorURLs[0]
		for eventName, _ in _eventNamesSelected {
			(eventName): (#BindDependencySymbol & {
				graph: _eventImportGraph...
				key: {
					kind:      "event"
					namespace: "base"
					id: eventName...
				}
				input: [{
					via: owner...
					original_owner: owner...
				}]
			}).binding...
		}
	}
}
dependencySelectorInput: {metrics: metricSelectorInput, events: eventSelectorInput}
unmatchedDependencySelectors: {
	metrics: unmatchedMetricSelectors
	events:  unmatchedEventSelectors
}

_semanticEvents: {
	for name, entry in _mixedRelayEvents {
		(name): {
			json.Unmarshal(json.Marshal(entry.row.payload))
			provenance: {
				source: entry.binding.selected_owner...
			}
		}
	}
	if _usesEventSelectors && len(json.Marshal(_eventImportChecks)) > 0 {
		let catalog = _eventImportCatalogs[0]
		for eventName, binding in _eventImportBindings {
			(eventName): {
				json.Unmarshal(json.Marshal(catalog.events[eventName].resolved))
				provenance: {
					source: binding.selected_owner...
				}
			}
		}
	}
	for eventName, event in registry.events {
		(eventName): {
			name: eventName...
			for k, v in event if !list.Contains(["attributes", "attribute_entries", "requirement_level", "entity_associations", "deprecated"], k) {
				(k): v...
			}
			for k, v in event if k == "deprecated" {
				deprecated: (#AuthoredEventDeprecation & {
					id: eventName...
					targets: _localEventNames...
					input: v...
				}).value...
			}
			requirement_level: (*"recommended" | #SignalRequirement)...
			for k, v in event if k == "requirement_level" {
				(k): v...
			}
			for k, refs in event if k == "entity_associations" {
				entity_associations: (#ResolveAssociations & {
					input: refs...
				}).value...
			}
			attributes: {
				if event.attribute_entries != _|_ {
					let expansion = (#ExpandEntries & {
						consumer: "event.\(eventName)"
						available: _groupsForInclusion...
						public:    true
						selfExcluded: (#IsExcluded & {
							input: event...
						}).value...
						entries: event.attribute_entries...
					}).result

					// TODO(cue-fix): under the old semantics the embedding below closed the
					// enclosing struct when the comprehension fired; it no longer does.
					(#BindGroupUse & {
						references: expansion.rows...
						consumer: eventName...
					}).value...
				}
				for attributeKey, use in event.attributes {
					(attributeKey): (#ResolveAttribute & {
						base: _effectiveAttributes[attributeKey]...
						key: attributeKey...
						ref: use...
					}).value...
				}
			}
		}
	}
}

_semanticEntities: {
	for entityType, entity in registry.entities {
		(entityType): {
			type: entityType...
			for k, v in entity if !list.Contains(["identity", "description", "requirement_level"], k) {
				(k): v...
			}
			requirement_level: (*"recommended" | #SignalRequirement)...
			for k, v in entity if k == "requirement_level" {
				(k): v...
			}
			identity: [for attributeKey in list.SortStrings(entity.identity) {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				{
					key: attributeKey...
					_localDefinitions[attributeKey]...
				}
			}]
			description: {
				for attributeKey, use in entity.description {
					(attributeKey): (#ResolveAttribute & {
						base: _effectiveAttributes[attributeKey]...
						key: attributeKey...
						ref: use...
					}).value...
				}
			}
		}
	}
}

// The identity set is immutable, but existing components can override
// descriptive fields. Association IDs identify the refinement; the
// embedded entity keeps the parent's concrete type.
#RefinedEntity: {
	base:     #ResolvedEntity
	patch:    #EntityRefinement
	consumer: string
	let identityKeys = [for item in base.identity {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		item.key...
	}]
	let overlays = [for field, items in patch if field == "identity" for item in items {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		item...
	}]
	let overlayKeys = [for item in overlays {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		item.ref...
	}]
	let descEdits = [for field, items in patch if field == "description" for item in items {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		item...
	}]
	value: #ResolvedEntity & {
		if (#IsExcluded & {
			input: base...
		}).value {
			error("refining a dependency-excluded entity is outside this scope")
		}

		if !list.UniqueItems(overlayKeys) {error("duplicate identifying attribute patch in \(consumer)")}
		for key in overlayKeys if !list.Contains(identityKeys, key) {
			error("attribute \(key) cannot become an identifying attribute in \(consumer)")
		}
		for edit in descEdits for field, key in edit
		if (field == "ref" || field == "unref") && list.Contains(identityKeys, key) {
			error("identifying attribute \(key) cannot move to or be removed via description in \(consumer)")
		}
		let changed = [for field, _ in patch if list.Contains(["brief", "note", "stability", "deprecated"], field) {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			field...
		}]
		for field, val in base if field != "identity" && field != "description" && field != "annotations" && !list.Contains(changed, field) {
			(field): val...
		}
		for field, val in patch if list.Contains(changed, field) {
			(field): val...
		}
		_mergedAnnotations: (#MergeTypedPolicyAnnotations & {parent: base, child: patch}).value
		if len(_mergedAnnotations) > 0 {
			annotations: _mergedAnnotations...
		}
		identity: [
			for component in base.identity {
				if !list.Contains(overlayKeys, component.key) {
					// TODO(cue-fix): under the old semantics the embedding below closed the
					// enclosing struct when the comprehension fired; it no longer does.
					component...
				}
				for change in overlays if change.ref == component.key {
					let supplied = [for field, _ in change {
						// TODO(cue-fix): under the old semantics the embedding below closed the
						// enclosing struct when the comprehension fired; it no longer does.
						field...
					}]
					for field, val in component if !list.Contains(supplied, field) {
						(field): val...
					}
					for field, val in change if field != "ref" && field != "annotations" {
						(field): val...
					}
					if change.annotations != _|_ {
						let mergedAnnotations = (#MergeAttributeUseAnnotations & {
							layers: [for layer in [component, change] for k, v in layer if k == "annotations" {
								// TODO(cue-fix): under the old semantics the embedding below closed the
								// enclosing struct when the comprehension fired; it no longer does.
								v...
							}]
						}).value
						if len(mergedAnnotations) > 0 || component.annotations != _|_ {
							annotations: mergedAnnotations...
						}
					}

					examples?: (#TypedAttributeExamples & {
						kind: component.type...
					}).value...
				}
			},
		]
		description: (#RefineSignalAttributes & {
			parent:       base.description
			instructions: descEdits
			consumer:     consumerAlias
			excluded:     false
		}).value
	}
	let consumerAlias = consumer
}
_semanticEntityRefinements: {
	for raw, decl in registry.entity_refinements {
		let id = strings.TrimPrefix(raw, "entity.")
		let sourceRef = decl.ref
		let baseType = {
			if list.Contains(_declaredEntityTypes, sourceRef) {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				sourceRef...
			}
			if !list.Contains(_declaredEntityTypes, sourceRef) {strings.TrimPrefix(sourceRef, "entity.")}
		}
		(id): {
			if id == "" || list.Contains(_declaredEntityTypes, id) {
				error("invalid or conflicting entity refinement id \(raw)")
			}
			if !list.Contains(_declaredEntityTypes, baseType) {
				error("entity refinement \(raw) requires a local base parent: \(sourceRef)")
			}
			if list.Contains(_declaredEntityTypes, baseType) {
				sourceID: raw...
				parent:   baseType
				declaration: decl...
				resolved: (#RefinedEntity & {
					base: _semanticEntities[baseType]...
					patch:    decl...
					consumer: id
				}).value...
			}
		}
	}
}

#MergeTypedPolicyAnnotations: {
	parent: {...}
	child:  {...}
	metric: *false | bool
	value: {
		if metric {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			#MetricPolicyAnnotations...
		}
		if !metric {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			#SignalPolicyAnnotations...
		}
		let parentAnnotations = [for k, v in parent if k == "annotations" {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			v...
		}]
		let childAnnotations = [for k, v in child if k == "annotations" {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			v...
		}]
		let namespaces = list.Concat([
			for entry in list.Concat([parentAnnotations, childAnnotations]) {[for ns, _ in entry {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				ns...
			}]},
		])
		for annotation, _ in {for ns in namespaces {(ns): true}} if !metric || annotation != "config" {
			(annotation): {
				let childNamespace = [for x in childAnnotations for k, v in x if k == annotation {
					// TODO(cue-fix): under the old semantics the embedding below closed the
					// enclosing struct when the comprehension fired; it no longer does.
					v...
				}]
				let childKeys = list.Concat([for x in childNamespace {[for k, _ in x {
					// TODO(cue-fix): under the old semantics the embedding below closed the
					// enclosing struct when the comprehension fired; it no longer does.
					k...
				}]}])
				for x in parentAnnotations for ns, body in x if ns == annotation
				for key, leaf in body if !list.Contains(childKeys, key) {
					(key): leaf...
				}
				for body in childNamespace {
					// TODO(cue-fix): under the old semantics the embedding below closed the
					// enclosing struct when the comprehension fired; it no longer does.
					body...
				}
			}
		}
		if metric {
			let baseConfig = [for body in parentAnnotations for ns, v in body if ns == "config" {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				v...
			}]
			let patchConfig = [for body in childAnnotations for ns, v in body if ns == "config" {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				v...
			}]
			if len(baseConfig) > 0 && len(patchConfig) == 0 {
				config: baseConfig[0]...
			}
			if len(baseConfig) == 0 && len(patchConfig) > 0 {
				config: patchConfig[0]...
			}
			if len(baseConfig) > 0 && len(patchConfig) > 0 {
				config: (#MergeMetricConfig & {
					parent: baseConfig[0]...
					child: patchConfig[0]...
				}).value...
			}
		}

	}
}

#EventRefinementProjection: {
	refinementID: string
	base:         {...}
	input:        #EventRefinement
	let fields = [for k, _ in input {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		k...
	}]
	value: {
		// The authored child is locally defined even when inherited
		// attribute slots still belong to the provider.
		for k, v in base if k != "provenance" && k != "annotations" && !list.Contains(fields, k) {
			(k): v...
		}
		for k, v in input if list.Contains(["brief", "note", "stability"], k) {
			(k): v...
		}

		_mergedAnnotations: (#MergeTypedPolicyAnnotations & {parent: base, child: input}).value
		if len(_mergedAnnotations) > 0 {
			annotations: _mergedAnnotations...
		}
		for k, v in input if k == "deprecated" {
			deprecated: (#AuthoredEventDeprecation & {
				id:      refinementID...
				targets: list.Concat([_localEventNames, _localEventRefinementIDs])
				input: v...
			}).value...
		}

		for k, entries in input if k == "attributes" {
			// A published group has already lost requirement omission. Keep
			// this lane on local authored groups until external parity exists.
			//
			attributes: (#RefineSignalAttributes & {
				parent: base.attributes...
				instructions:    entries...
				consumer:        "event.\(refinementID)"
				excluded:        false
				localGroupsOnly: true
			}).value...
		}

		// Iterate supplied fields rather than testing list length. An explicit
		// empty expression replaces the base; only omission inherits it.
		for k, refs in input if k == "entity_associations" {
			entity_associations: (#ResolveAssociations & {
				input: refs...
			}).value...
		}
	}
}

#EventParentPin: {
	schema_url:          #SchemaURL
	event:               string & !=""
	selected_schema_url: #SchemaURL & !=schema_url
	original_evidence:   "available" | "unavailable"
}
#EventParentUpgrade: {
	selected:  #UpgradePackage
	original?: #UpgradePackage
}
_eventParentPins: [for k, v in registry if k == "event_parent" {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	v...
}]
_eventParentSnapshots: [for k, v in dependencyInputs if k == "eventParentSnapshot" {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	v...
}]
_eventParentUpgrades: [for k, v in dependencyInputs if k == "eventParentUpgrade" {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	v...
}]
_eventParentInputCount: len(_eventParentPins) & len(_eventParentSnapshots) & len(_eventParentUpgrades)
_eventParentURLs: [for pin in _eventParentPins for url in [pin.schema_url, pin.selected_schema_url] {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	url...
}]

// Retain the numeric kinds that structural equality distinguished before
// v0.18. Scalar numeric equality alone (even after a JSON round trip) loses
// the int/float distinction. This shape preserves it at every present path.
#EventParentMetadataNumericKinds: {
	input: int
	value: "int"
} | {
	input: float
	value: "float"
} | {
	input: null | bool | string
	value: null
} | {
	input: [..._]
	value: [for item in input {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		(#EventParentMetadataNumericKinds & {
			input: item...
		}).value...
	}]
} | {
	input: {...}
	value: {for k, v in input {
		(k): (#EventParentMetadataNumericKinds & {
			input: v...
		}).value...
	}}
}

#EventParentMetadataComparable: {
	input: {...}
	let source = input
	value: json.Unmarshal(json.Marshal({
		data:         source
		numericKinds: (#EventParentMetadataNumericKinds & {input: source}).value
	}))
}

#UpgradeEventParentBinding: {
	key:     string
	bound:   #ResolvedAttributeUse
	upgrade: #EventParentUpgrade
	let replacement = upgrade.selected.attributes[key].definition
	let originals = [for k, package in upgrade if k == "original"
	for name, item in package.attributes if name == key {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		item.definition...
	}]
	value: #ResolvedAttributeUse & {
		type:              replacement.type
		stability:         replacement.stability
		requirement_level: bound.requirement_level
		provenance: source: upgrade.selected.schema_url
		for field in ["brief", "note", "examples", "annotations"] {
			let prior = {for k, v in bound if k == field {
				(k): v...
			}}
			let replace = {
				if len(originals) == 0 {len(prior) == 0}
				if len(originals) == 1 {
					let original = {for k, v in originals[0] if k == field {
						(k): v...
					}}
					let boundComparable = (#EventParentMetadataComparable & {input: prior}).value
					let originalComparable = (#EventParentMetadataComparable & {input: original}).value
					boundComparable == originalComparable
				}
			}
			if !replace {prior}
			if replace {for k, v in replacement if k == field {
				(k): v...
			}}
		}
	}
}

_selectedEventParentInputs: [for eventPin in _eventParentPins {
	pin:      eventPin
	snapshot: _eventParentSnapshots[0]
	upgrade:  _eventParentUpgrades[0]
	let original = (#ReleaseURL & {
		url: snapshot.member_schema_url...
	})
	let selected = (#ReleaseURL & {
		url: pin.selected_schema_url...
	})
	checks: {
		parent:      snapshot.schema_url & pin.schema_url & !=original.url
		event:       snapshot.resolved.name & pin.event
		selectedPin: upgrade.selected.schema_url & pin.selected_schema_url
		sameFamily:  original.family & selected.family
		sameMajor:   original.numbers[0] & selected.numbers[0]
		ascending: true & (selected.numbers[1] > original.numbers[1] ||
			(selected.numbers[1] == original.numbers[1] && selected.numbers[2] > original.numbers[2]))
		noOtherDependencies: 0 & len(list.Concat([_providerURLs, _expectedProviderURLs, catalogURLs,
			selectedUpgradeURLs, _groupProviderURLs, selectedGroupURLs]))
		unshadowed: false & list.Contains(_localEventNames, pin.event)
		used: true & list.Contains([for _, decl in registry.event_refinements {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			decl.ref...
		}], pin.event)
		originalEvidence: [for k, v in upgrade if k == "original" {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			v.schema_url...
		}]
		if pin.original_evidence == "available" {originalEvidence: [original.url]}
		if pin.original_evidence == "unavailable" {originalEvidence: []}
		bindings: [
			for key, attr in snapshot.resolved.attributes {
				owner:   original.url & attr.provenance.source
				visible: true & upgrade.selected.attributes[key].visible
				noBoundDeprecation: [for k, _ in attr if k == "deprecated" {
					// TODO(cue-fix): under the old semantics the embedding below closed the
					// enclosing struct when the comprehension fired; it no longer does.
					k...
				}] & []
			},
		] & list.MinItems(1)
		noAssociations: [for k, refs in snapshot.resolved if k == "entity_associations" {len(refs)}] & [...0]
	}
	// Keep all checked bindings in the canonical parent, even when the
	// child removes one. Publication only contains the terminal child.
	selectedParent: #ResolvedEvent & {
		if len(json.Marshal(checks)) > 0 {
			for k, v in snapshot.resolved if k != "attributes" {
				(k): v...
			}
			attributes: {for attrKey, attr in snapshot.resolved.attributes {
				let evidence = upgrade

				(attrKey): (#UpgradeEventParentBinding & {
					key: attrKey...
					bound: attr...
					upgrade: evidence...
				}).value...
			}}
		}
	}
}]

// Named refinement lookup is independent of base-event enumeration.
#NamedEventRefinementPin: {
	schema_url: #SchemaURL
	id:         string & !=""
}
_namedEventRefinementPins: [for k, v in registry if k == "event_refinement_parent" {

	close(v)...
}]
_namedEventRefinementSnapshots: [for k, v in dependencyInputs if k == "eventRefinementSnapshot" {

	close(v)...
}]
_namedEventRefinementURLs: [for pin in _namedEventRefinementPins {

	pin.schema_url...
}]
_namedEventRefinementInputs: [for refPin in _namedEventRefinementPins {
	pin:      refPin
	snapshot: _namedEventRefinementSnapshots[0]
	checks: {
		providerDependencies: snapshot.dependencies & []
		orderedBindings: snapshot.binding_order & list.SortStrings([for key, _ in snapshot.resolved.attributes {

			key...
		}])
		id:         pin.id & snapshot.id & !=snapshot.resolved.name
		provider:   pin.schema_url & snapshot.schema_url & snapshot.signal_source
		unshadowed: false & list.Contains(list.Concat([_localEventNames, _localEventRefinementIDs]), pin.id)
		used: true & list.Contains([for _, decl in registry.event_refinements {

			decl.ref...
		}], pin.id)
		noOtherDependencies: _directDependencyURLs & [pin.schema_url]
		owners: [for _, attr in snapshot.resolved.attributes {

			(attr.provenance.source & pin.schema_url)...
		}]
		noAssociations: [for k, refs in snapshot.resolved if k == "entity_associations" {len(refs)}] & [...0]
	}
	selected: #ResolvedEvent & {
		if len(json.Marshal(checks)) > 0 {

			close(snapshot.resolved)...
		}
	}
}]

// NOTE(cue-fix): the __reclose wrapper below may not be needed: it only closes
// the struct if one of the spread values in it is a closed struct.
_eventRefinementBases: __reclose({
	_semanticEvents...
	for input in _selectedEventParentInputs {
		(input.pin.event): input.selectedParent...
	}
	for input in _namedEventRefinementInputs {
		(input.pin.id): input.selected...
	}
})

_semanticEventRefinements: {
	for id, refinement in registry.event_refinements {
		(id): (#EventRefinementProjection & {
			refinementID: id...
			base: _eventRefinementBases[refinement.ref]...
			input: refinement...
		}).value...
	}
}

// A native V2 refinement names a base span. The scoped V1 bridge
// also admits a single refinement-parent edge, independently identified
// by its authoring stage. The embedded wire type is its immediate parent.
_localSpanTypes: [for name, _ in registry.spans {

	name...
}]
_localSpanRefinementIDs: [
	for raw, _ in registry.span_refinements {strings.TrimPrefix(raw, "span.")},
] & list.UniqueItems()
_spanRefinementInputs: {
	for raw, decl in registry.span_refinements {
		let id = strings.TrimPrefix(raw, "span.")
		(id): {
			if id == "" || list.Contains(_localSpanTypes, id) {
				error("invalid or conflicting span refinement id \(raw)")
			}

			sourceID: raw...
			parent: {
				if list.Contains(_localSpanTypes, decl.ref) {

					decl.ref...
				}
				if !list.Contains(_localSpanTypes, decl.ref) {strings.TrimPrefix(decl.ref, "span.")}
			}
			declaration: decl...
		}
	}
}
#LocalSpanRefinementInput: {
	sourceID:    string & !=""
	parent:      string & !=""
	declaration: #SpanRefinement
}
#ApplyLocalSpanRefinement: {
	id:           string & !=""
	entry:        #LocalSpanRefinementInput
	input:        #ResolvedSpan
	selectedName: #ResolvedSpanName
	let decl = entry.declaration
	let base = input
	let mergedAnnotations = (#MergeTypedPolicyAnnotations & {parent: base, child: decl}).value
	let bound = {
		if decl.attributes == _|_ {
			close(base.attributes)...
		}
		if decl.attributes != _|_ {
			close((#RefineSignalAttributes & {
				parent: base.attributes...
				instructions:     decl.attributes...
				consumer:         "span.\(id)"
				excluded:         false
				preserveSampling: true
			}).value)...
		}
	}

	// NOTE(cue-fix): the __reclose wrapper below may not be needed: it only closes
	// the struct if one of the spread values in it is a closed struct.
	value: __reclose({
		entry...
		resolved: #ResolvedSpan & {
			type: entry.parent
			let metadata = [for k, v in decl if list.Contains(["brief", "note", "stability", "deprecated"], k) if k != "brief" || v != "" {
				k...
			}]
			for k, v in base if !list.Contains(["type", "annotations", "name", "attributes"], k) && !list.Contains(metadata, k)
			if k != "note" || decl.legacy_omit_parent_note == _|_ {
				(k): v...
			}
			for k, v in decl if list.Contains(metadata, k) {
				(k): v...
			}
			if len(mergedAnnotations) > 0 {
				annotations: mergedAnnotations...
			}
			attributes: bound
			name:       (#SpanNameBindings & {name: selectedName, bindings: bound, consumer: entry.sourceID}).value
		}
	})
}
#IsNestedLegacySpan: {
	declaration: #SpanRefinement
	value: list.Contains([for k, v in declaration if k == "legacy_same_kind_parent" {
		v...
	}], "refinement")
}
_baseSpanRefinements: {
	for refinementID in _localSpanRefinementIDs
	let selected = _spanRefinementInputs[refinementID]
	let decl = selected.declaration
	if !(#IsNestedLegacySpan & {
		declaration: decl...
	}).value {
		(refinementID): {
			if !list.Contains(_localSpanTypes, selected.parent) {
				error("span refinement \(selected.sourceID) requires a local base parent: \(decl.ref)")
			}
			if list.Contains(_localSpanTypes, selected.parent) {
				close((#ApplyLocalSpanRefinement & {
					entry: selected...
					id: refinementID...
					input: _semanticSpans[selected.parent]...
					selectedName: {
						if decl.name == _|_ {
							close((#ResolveSpanName & {
								authored: registry.spans[selected.parent].name...
							}).value)...
						}
						if decl.name != _|_ {
							close((#ResolveSpanName & {
								authored: decl.name...
							}).value)...
						}
					}
				}).value)...
			}
		}
	}
}

// NOTE(cue-fix): the __reclose wrapper below may not be needed: it only closes
// the struct if one of the spread values in it is a closed struct.
_semanticSpanRefinements: __reclose({
	_baseSpanRefinements...
	for refinementID in _localSpanRefinementIDs
	let selected = _spanRefinementInputs[refinementID]
	let decl = selected.declaration
	if (#IsNestedLegacySpan & {
		declaration: decl...
	}).value {
		(refinementID): {
			let parent = _baseSpanRefinements[selected.parent]
			if parent == _|_ {
				error("span refinement \(selected.sourceID) requires a first-level V1 span parent: \(decl.ref)")
			}
			if parent != _|_ {
				// Exact input lane: no V2 refinement parent or explicit signal
				// requirement can impersonate a projected V1 parent.
				if !list.Contains([for k, v in parent.declaration if k == "legacy_same_kind_parent" {
					v...
				}], "base") {
					error("span refinement \(selected.sourceID) requires a first-level V1 span parent: \(decl.ref)")
				}
				if registry.spans[parent.parent].requirement_level != _|_ || decl.name == _|_ {
					error("unsupported V1 nested span metadata: \(selected.sourceID)")
				}

				close((#ApplyLocalSpanRefinement & {
					entry: selected...
					id: refinementID...
					input: parent.resolved...
					selectedName: (#ResolveSpanName & {
						authored: decl.name...
					}).value...
				}).value)...
			}
		}
	}
})

#MetricNonOptInBindings: {
	input: #ResolvedMetric
	keys: list.SortStrings([
		for key, attr in input.attributes
		// Compare the selected value, not whether its constraints permit opt_in.
		// Pinned compatibility Rego exempts only the literal, unlike
		// the stability rule (which also exempts explained opt-in).
		if attr.requirement_level != "opt_in" {
			key...
		},
	])
}

// Project the effective binding stability, not its declaration requirement
// or the containing metric's stability.
#MetricStableBindings: {
	input: #ResolvedMetric
	keys: list.SortStrings([
		for key, attr in input.attributes if attr.stability == "stable" {
			key...
		},
	])
}

// Stock labels only nonempty member sets as enums.
#PolicyAttributeType: #NamedAttributeType | "enum" | close({members: []})
#PolicyAttributeTypeTag: {
	input: #ConcreteAttributeType
	tag:   #PolicyAttributeType
	if (input & #NamedAttributeType) != _|_ {tag: (input & #NamedAttributeType)...}
	if input.members != _|_ {
		if len(input.members) > 0 {tag: "enum"}
		if len(input.members) == 0 {tag: {members: []}}
	}
}

#PolicyAttributeFacts: [string]: {
	stability: #V2SignalStability
	type:      #PolicyAttributeType
	members: [string]: {value: #EnumValue, stability: #V2SignalStability}
}
#ProjectPolicyAttributeFacts: {
	input: [string]: #ResolvedAttributeDefinition
	value: #PolicyAttributeFacts & close({
		for key, attr in input {
			(key): {
				stability: attr.stability...
				type: (#PolicyAttributeTypeTag & {
					input: attr.type...
				}).tag...
				members: close({
					if attr.type.members != _|_ {
						for member in attr.type.members {
							(member.id): {
								value: member.value...
								stability: member.stability...
							}
						}
					}
				})...
			}
		}
	})
}

// Stock protects every binding key of a baseline-stable event.
#PolicyEventFacts: [string]: {
	stability:    #EventStability
	binding_keys: [...string] & list.UniqueItems()
}
#ProjectPolicyEventFacts: {
	input: [string]: #ResolvedEvent
	value: #PolicyEventFacts & close({
		for name, event in input {
			(name): {
				stability: event.stability...
				binding_keys: list.SortStrings([for key, _ in event.attributes {
					key...
				}])
			}
		}
	})
}

// Stock protects all baseline binding keys, including opt-in and unstable attributes.
#PolicySpanFacts: [string]: {
	stability:    #V2SignalStability
	kind:         #SpanKind
	binding_keys: [...string] & list.UniqueItems()
}
#ProjectPolicySpanFacts: {
	input: [string]: #ResolvedSpan
	value: #PolicySpanFacts & close({
		for name, span in input {
			(name): {
				stability: span.stability...
				kind: span.kind...
				binding_keys: list.SortStrings([for key, _ in span.attributes {
					key...
				}])
			}
		}
	})
}

#PolicyEntityFacts: [string]: {
	stability:        "stable" | "development"
	identity_keys:    [...string] & list.UniqueItems()
	description_keys: [...string] & list.UniqueItems()
}
#ProjectPolicyEntityFacts: {
	input: [string]: #ResolvedEntity
	value: #PolicyEntityFacts & close({
		for name, entity in input {
			(name): {
				stability: entity.stability...
				identity_keys: list.SortStrings([for attr in entity.identity {
					attr.key...
				}])
				description_keys: list.SortStrings([for key, _ in entity.description {
					key...
				}])
			}
		}
	})
}

#PolicyAttributeGroupFact: {
	stability:           #V2SignalStability
	binding_keys:        [...string] & list.UniqueItems()
	non_opt_in_bindings: [...string] & list.UniqueItems()
}
#PolicyAttributeGroupFacts: [string]: #PolicyAttributeGroupFact
#ProjectPolicyAttributeGroupFacts: {
	input: #ResolvedRegistry
	value: #PolicyAttributeGroupFacts & close({
		for field, groups in input if field == "attribute_groups"
		for id, group in groups if group.declaration.visibility == "public" {
			(id): {
				stability: group.declaration.stability...
				binding_keys: list.SortStrings([for key, _ in group.attributes {
					key...
				}])
				non_opt_in_bindings: list.SortStrings([
					for key, attr in group.attributes
					// This compatibility policy only exempts the literal form.
					if attr.requirement_level != "opt_in" {
						key...
					},
				])
			}
		}
	})
}

// Export only the effective facts that the supported baseline rules compare.
#PolicyBaselineFacts: {
	entities:         #PolicyEntityFacts
	attribute_groups: #PolicyAttributeGroupFacts
	events:           #PolicyEventFacts
	attributes:       #PolicyAttributeFacts
	spans:            #PolicySpanFacts
	span_types:       [...string] & list.UniqueItems()
	metrics: [string]: {
		stability:           #V2SignalStability
		instrument:          #Instrument
		unit:                string & !=""
		stable_bindings:     [...string] & list.UniqueItems()
		non_opt_in_bindings: [...string] & list.UniqueItems()
	}
}

// Shared semantic contract. Source references above resolve once into
// this graph; wire indices, template contexts and diagnostics are projections.
#ResolvedAssociation: {
	type:        string & !=""
	provenance?: {source: #SchemaURL}
	one_of?:     _|_
	all_of?:     _|_
} | {one_of: [#ResolvedAssociation, ...#ResolvedAssociation], type?: _|_, provenance?: _|_, all_of?: _|_} |
	{all_of: [#ResolvedAssociation, ...#ResolvedAssociation], type?: _|_, provenance?: _|_, one_of?: _|_}

#ResolvedAttributeUse: {
	#ResolvedAttributeDefinition...
	requirement_level: #Requirement
	provenance?:       {source: #SchemaURL}
}

#ResolvedIdentityComponent: {
	#ResolvedAttributeDefinition...
	key: string & !=""
}

#ResolvedSignal: {
	#ResolvedSignalMetadata...
	stability: "stable" | "development"
}

#ResolvedSignalMetadata: {
	brief:             string & !=""
	requirement_level: #SignalRequirement
	deprecated?:       #V2Deprecation
}

#ResolvedMetric: {
	#ResolvedSignalMetadata...
	stability:            #V2SignalStability
	note?:                string
	annotations?:         #MetricPolicyAnnotations
	name:                 string
	instrument:           #Instrument
	unit:                 string & !=""
	provenance?:          {source: #SchemaURL}
	entity_associations?: [...#ResolvedAssociation]
	attributes: [string]: #ResolvedAttributeUse
}

#ResolvedSpanLink: {
	ref:        string & !=""
	brief?:     string
	note?:      string
	attributes: [...__closeAll({#ResolvedAttributeUse..., key: string & !=""})]
}

#ResolvedSpan: {
	#ResolvedSignalMetadata...
	stability:            #V2SignalStability
	type:                 string & !=""
	kind:                 #SpanKind
	name:                 #ResolvedSpanName
	note?:                string
	annotations?:         #SpanPolicyAnnotations
	entity_associations?: [...#ResolvedAssociation]
	links?:               [#ResolvedSpanLink, ...#ResolvedSpanLink]
	attributes: [string]: __closeAll({
		#ResolvedAttributeUse...
		sampling_relevant?: bool
	})
}

#ResolvedEvent: {
	#ResolvedSignalMetadata...
	stability:            #EventStability
	name:                 string & !=""
	note?:                string
	entity_associations?: [...#ResolvedAssociation]
	attributes: [string]: #ResolvedAttributeUse
	annotations?: #EventAnnotations
	provenance?:  {source: #SchemaURL}
}

// The lookup identity may differ from the embedded event name.
#PublishedEventRefinementSnapshot: {
	schema_url:           #SchemaURL
	id:                   string & !=""
	signal_source:        #SchemaURL
	dependencies:         [...#SchemaURL] & list.UniqueItems()
	explicit_requirement: {requirement_level?: #SignalRequirement}
	binding_order:        [...string] & list.UniqueItems()
	resolved:             #ResolvedEvent
}

// Package snapshot only. A selected owner and an old canonical definition
// are separate resolution inputs, not reconstructible authored declarations.
#PublishedEventParent: {
	schema_url:           #SchemaURL
	member_schema_url:    #SchemaURL & !=schema_url
	explicit_requirement: {requirement_level?: #SignalRequirement}
	resolved:             #ResolvedEvent
}

#ResolvedEntity: {
	#ResolvedSignal...
	annotations?: #EntityPolicyAnnotations
	type:         string & !=""
	note?:        string
	identity:     [#ResolvedIdentityComponent, ...#ResolvedIdentityComponent]
	description: [string]: #ResolvedAttributeUse
}

#Publication: {
	schema_url:   #SchemaURL
	stability?:   #V2SignalStability
	description?: string
}
publication?: #Publication

// Internal boundary for an explicitly checked local staged span publication.
#VerifiedStagedSpanImport: {
	graph:   #SelectedDependencyGraph
	binding: #DependencySymbolBinding & {symbol: {kind: "span", namespace: "base"}}
	let id = binding.symbol.id
	payload:              #ResolvedSpan & {type: id}
	binding_order:        [...string] & list.UniqueItems()
	explicit_requirement: {requirement_level?: #SignalRequirement}
	metric?: {
		binding: #DependencySymbolBinding & {symbol: {kind: "metric", namespace: "base"}}
		let metricID = binding.symbol.id
		payload:              #ResolvedMetric & {name: metricID, provenance: source: binding.selected_owner}
		explicit_requirement: {requirement_level?: #SignalRequirement}
	}
	if list.SortStrings(binding_order) != list.SortStrings([for k, _ in payload.attributes {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		k...
	}]) {
		error("staged span binding order differs from canonical bindings")
	}
}
_verifiedStagedSpanImport?: #VerifiedStagedSpanImport
_usesVerifiedStagedSpan:    _verifiedStagedSpanImport != _|_
_usesPairedStagedMetric:    _usesVerifiedStagedSpan && _verifiedStagedSpanImport.metric != _|_

// Import-only checked base selections from one staged declaration graph.
#VerifiedStagedBaseSelectors: {
	graph: #SelectedDependencyGraph
	metrics: [string]~(ID,_): {
		binding:              #DependencySymbolBinding & {symbol: {kind: "metric", namespace: "base", id: ID}}
		payload:              #ResolvedMetric & {name: ID, provenance: source: binding.selected_owner}
		explicit_requirement: {requirement_level?: #SignalRequirement}
	}
	spans: [string]~(ID,_): {
		binding:              #DependencySymbolBinding & {symbol: {kind: "span", namespace: "base", id: ID}}
		payload:              #ResolvedSpan & {type: ID}
		explicit_requirement: {requirement_level?: #SignalRequirement}
		binding_order:        [...string] & list.UniqueItems()
		if list.SortStrings(binding_order) != list.SortStrings([for key, _ in payload.attributes {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			key...
		}]) {
			error("staged selected span order differs from canonical bindings")
		}
	}
	events?: [string]~(ID,_): {
		binding:              #DependencySymbolBinding & {symbol: {kind: "event", namespace: "base", id: ID}}
		payload:              #ResolvedEvent & {name: ID, provenance: source: binding.selected_owner}
		explicit_requirement: {requirement_level?: #SignalRequirement}
		binding_order:        [...string] & list.UniqueItems()
		if list.SortStrings([for key, _ in payload.attributes {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			key...
		}]) != binding_order {
			error("staged selected event order cannot be preserved by the canonical event projection")
		}
	}
}
_verifiedStagedBaseSelectors?: #VerifiedStagedBaseSelectors
_usesStagedBaseSelectors:      _verifiedStagedBaseSelectors != _|_

// An imported group is a resolved publication row, not an invented local
// declaration or a collection of publicly declared member attributes.
#ResolvedImportedPublicGroup: {
	#PublicAttributeGroupMetadata...
	id:            string & !=""
	provenance:    {source: #DependencyGraphURL}
	binding_order: [...string] & list.UniqueItems()
	let exactOwner = provenance.source
	attributes: [string]: #ResolvedAttributeUse & {provenance: source: exactOwner}
	if list.SortStrings(binding_order) != list.SortStrings([for key, _ in attributes {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		key...
	}]) {
		error("verified public group order does not match its exact bound members")
	}
}
#VerifiedStagedPublicGroupImport: {
	graph:   #SelectedDependencyGraph & {root_schema_url: #DependencyGraphURL}
	binding: #DependencySymbolBinding & {symbol: {kind: "attribute_group", namespace: "base"}}
	let selectedURL = binding.selected_owner
	let selectedFamily = (#ReleaseURL & {url: selectedURL}).family
	payload:   #ResolvedImportedPublicGroup & {id: binding.symbol.id, provenance: source: selectedURL}
	admission: *"direct" | "exact_carrier"
	if graph.selected_by_family[selectedFamily] != selectedURL ||
		!list.Contains(graph.closure, selectedURL) || graph.observed[selectedURL] != [] {
		error("verified staged public group requires an exact selected closed owner")
	}
	if admission == "direct" {
		if !list.Contains(graph.direct, selectedURL) ||
			binding.encounters != [{
				via: selectedURL...
				original_owner: selectedURL...
			}] {
			error("verified staged public group requires the exact closed direct owner")
		}
	}
	if admission == "exact_carrier" {
		graph: direct: [#DependencyGraphURL]
		let relayURL = graph.direct[0]
		binding: encounters: [{
			via: relayURL...
			original_owner: selectedURL...
		}]
		if relayURL == selectedURL || graph.observed[relayURL] != [selectedURL] ||
			list.SortStrings(graph.closure) != list.SortStrings([relayURL, selectedURL]) {
			error("verified public group re-export requires the exact carrier-to-owner graph")
		}
	}
	if (#IsExcluded & {
		input: payload...
	}).value {
		error("verified staged public group cannot publish an excluded import")
	}
}

// A malformed supplied proof is not an absent proof. Reading the length
// of this typed list fails closed on a contradictory supplied entry.
_verifiedStagedPublicGroupImports: *[] | [#VerifiedStagedPublicGroupImport]
_usesVerifiedStagedPublicGroup:    len(_verifiedStagedPublicGroupImports) > 0

#ResolvedRegistry: {
	model_version: "weaver.cue/resolved/1"
	publication?:  #Publication
	dependencies: {
		direct:  [...#SchemaURL] & list.UniqueItems()
		closure: [...#SchemaURL] & list.UniqueItems()
		observed: [#SchemaURL]: [...#SchemaURL] & list.UniqueItems()
	}
	dependency_symbols?: {
		metrics: [string]~(ID,_): __closeAll({#DependencySymbolBinding..., symbol: {kind: "metric", namespace: "base", id: ID}})
		events: [string]~(ID,_):  __closeAll({#DependencySymbolBinding..., symbol: {kind: "event", namespace: "base", id: ID}})
		spans?: [string]~(ID,_):  __closeAll({#DependencySymbolBinding..., symbol: {kind: "span", namespace: "base", id: ID}})
	}
	attributes: {
		local: [string]: #ResolvedAttributeDefinition
		visible: [string]: __closeAll({
			#ResolvedAttributeDefinition...
			provenance?: {source: #SchemaURL}
		})
	}
	external_attribute_groups?: [#SchemaURL]: [string]: [string]: #ResolvedAttributeUse
	imported_public_attribute_groups?: [string]~(ID,_): #ResolvedImportedPublicGroup & {id: ID}
	metric_attribute_entries?: [string]:                #GroupEntries
	span_attribute_entries?: [string]:                  #SpanGroupEntries
	span_binding_order?: [string]:                      [...string] & list.UniqueItems()
	event_attribute_entries?: [string]:                 #GroupEntries
	span_link_declarations?: [string]:                  [...#SpanLink]
	selected_event_parent?: {
		pin:       #EventParentPin
		published: #PublishedEventParent
		selected:  #ResolvedEvent
	}
	selected_event_refinement_parent?: {pin: #NamedEventRefinementPin, published: #PublishedEventRefinementSnapshot}
	attribute_groups?: [string]: {
		declaration: #AttributeGroup
		exclusions:  [...string]
		attributes: [string]: #ResolvedAttributeUse
	}
	metrics: [string]~(ID,_):  __closeAll({#ResolvedMetric..., name: ID})
	spans: [string]~(ID,_):    __closeAll({#ResolvedSpan..., type: ID})
	events: [string]~(ID,_):   __closeAll({#ResolvedEvent..., name: ID})
	entities: [string]~(ID,_): __closeAll({#ResolvedEntity..., type: ID})
	external_entities: [#SchemaURL]~(OWNER,_): [string]~(ID,_): #ExternalEntity & {
		type: ID
		stability_evidence?: provenance: source: OWNER
	}
	// Only authored definitions have reliable member value-presence data.
	explicit_enum_values?: [string]: [string]: #EnumValue
	// Presence is distinct from the effective (possibly defaulted) policy input.
	explicit_requirements: {
		metrics: [string]:  {requirement_level?: #SignalRequirement}
		spans: [string]:    {requirement_level?: #SignalRequirement}
		events: [string]:   {requirement_level?: #SignalRequirement}
		entities: [string]: {requirement_level?: #SignalRequirement}
	}
	refinements: {
		metrics?: [string]: {
			sourceID:             string
			declaration:          #MetricRefinement
			parent:               string
			explicit_requirement: {requirement_level?: #SignalRequirement}
			resolved:             #ResolvedMetric
		}
		spans: [string]: {
			sourceID:    string
			parent:      string
			declaration: #SpanRefinement
			resolved:    #ResolvedSpan
		}
		entities?: [string]: {
			sourceID:    string
			parent:      string
			declaration: #EntityRefinement
			resolved:    #ResolvedEntity
		}
		events: [string]: {
			parent:       string
			declaration?: #EventRefinement
			overrides:    [...(#EventRefinementMetadata | "entity_associations" | "attributes")] & list.UniqueItems()
			resolved:     #ResolvedEvent
		}
	}
}

// Public means wire-visible; dependency exclusion is a separate annotation.
_publicAttributeGroups: {
	for k, value in resolvedRegistry if k == "attribute_groups" {
		for groupID, group in value if group.declaration.visibility == "public" {
			(groupID): {
				id: groupID...
				attributes: group.attributes...
				for field, val in group.declaration if field != "visibility" && field != "attributes" {
					(field): val...
				}
			}
		}
	}

	for k, imported in resolvedRegistry if k == "imported_public_attribute_groups" {
		for id, group in imported {
			(id): {for field, value in group if field != "binding_order" {
				(field): value...
			}}
		}
	}
}
_publicAttributeGroupIDs: list.SortStrings([for id, _ in _publicAttributeGroups {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	id...
}])
_publicAttributeGroupMemberOrder: {
	for k, groups in resolvedRegistry if k == "attribute_groups" {
		for id, group in groups if group.declaration.visibility == "public" {
			(id): list.SortStrings([for key, _ in group.attributes {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				key...
			}])
		}
	}
	for k, groups in resolvedRegistry if k == "imported_public_attribute_groups" {
		for id, group in groups {
			(id): group.binding_order...
		}
	}
}
_orderedMetricNames: [for metricName, metric in registry.metrics if metric.attribute_entries != _|_ {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	metricName...
}]

let sourcePublication = publication
_localEnumKeys: [for key, attr in registry.attributes if attr.type.members != _|_ {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	key...
}]

#LegacyHelperAnnotationEdges: {
	helper: string
	let marked = helper
	if !list.Contains(_declaredGroupIDs, marked) {
		error("V1 annotation replacement has no declared private helper: \(marked)")
	}

	// Evaluate only on the V1 marker path. Do not perturb the generic
	// binders or schedule any of these checks on ordinary V2 inputs.
	for id, group in registry.attribute_groups {
		for entry in group.attributes for field, target in entry if field == "ref_group" {
			if target == marked || id == marked {
				error("nested V1 private helper annotation replacement is not supported: \(id)")
			}
		}
	}
	for name, metric in registry.metrics
	for field, entries in metric if field == "attribute_entries"
	for entry in entries for edge, target in entry
	if edge == "ref_group" && target == marked {
		if metric.legacy_replace_attribute_annotations == _|_ {
			error("annotated V1 private helper requires a V1 metric annotation overlay: \(name)")
		}
		if metric.legacy_replace_attribute_annotations != _|_ {
			for ref, _ in registry.legacy_helper_replace_attribute_annotations[marked]
			if metric.legacy_replace_attribute_annotations[ref] == _|_ {
				error("V1 metric annotation overlay is missing helper binding \(ref): \(name)")
			}
		}
	}
	for kind, signals in {
		span: registry.spans...
		event: registry.events...
	}
	for signal, value in signals
	for field, entries in value if field == "attribute_entries"
	for entry in entries for edge, target in entry if edge == "ref_group" && target == marked {
		error("V1 private helper annotations are not supported by \(kind) \(signal)")
	}
	for kind, signals in {
		span: registry.span_refinements...
		event: registry.event_refinements...
		metric: registry.metric_refinements...
	}
	for signal, value in signals
	for field, entries in value if field == "attributes"
	for entry in entries for edge, target in entry if edge == "ref_group" && target == marked {
		error("V1 private helper annotations are not supported by \(kind) refinement \(signal)")
	}
}

// Keep the private definition on the local wire without exposing an
// association from a non-private signal that consumers could not follow.
_privateEntityAssociationIDs: [
	for id, entity in registry.entities if (#IsExcluded & {
		input: entity...
	}).value {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		id...
	},
]
#LocalAssociationLeaves: {
	association: #ResolvedAssociation
	value: [
		for k, v in association if k == "type" && association.provenance == _|_ {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			v...
		},
		for k, v in association if k == "one_of" || k == "all_of"
		for child in v for typ in (#LocalAssociationLeaves & {
			association: child...
		}).value {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			typ...
		},
	]
}

resolvedRegistry: #ResolvedRegistry & {
	if len(_privateEntityAssociationIDs) > 0 {
		let associationSources = [
			for family in [_semanticMetrics, _semanticSpans, _semanticEvents]
			for signalID, item in family {id: signalID, signal: item},
			for family in [_semanticMetricRefinements, _semanticSpanRefinements]
			for signalID, item in family {id: signalID, signal: item.resolved},
			for signalID, item in _semanticEventRefinements {id: signalID, signal: item},
		]
		for entry in associationSources
		if !(#IsExcluded & {
			input: entry.signal...
		}).value
		for k, associations in entry.signal if k == "entity_associations"
		for a in associations for target in (#LocalAssociationLeaves & {
			association: a...
		}).value
		if list.Contains(_privateEntityAssociationIDs, target) {
			error("non-excluded signal \(entry.id) cannot associate with dependency-excluded entity \(target)")
		}
	}

	for owner, _ in _legacyMetricAuthoredNoteClears
	if !list.Contains([for name, _ in registry.metrics {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		name...
	}], owner) {
		error("V1 authored metric note clear has no declared owner: \(owner)")
	}
	for owner, _ in _legacyHelperAuthoredNoteClears {
		if !list.Contains(_declaredGroupIDs, owner) {
			error("V1 authored helper note clear has no declared owner: \(owner)")
		}
		if list.Contains(_declaredGroupIDs, owner) {
			let group = registry.attribute_groups[owner]
			if group.visibility != "internal" || group.retain_legacy_catalog == _|_ {
				error("V1 authored helper note clear requires a retained private helper: \(owner)")
			}
		}
	}
	if registry.legacy_helper_replace_attribute_annotations != _|_ {
		for helperID, _ in registry.legacy_helper_replace_attribute_annotations
		if len(json.Marshal(#LegacyHelperAnnotationEdges & {
			helper: helperID...
		})) == 0 {
			error("invalid V1 private helper annotation edges for \(helperID)")
		}
	}
	if len(json.Marshal(_legacyHelperSamplingChecks)) == 0 {error("invalid V1 helper sampling metadata")}
	for renameID, definition in registry.attributes if definition.deprecated != _|_ {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		(#RenameTarget & {
			kind: "Attribute"
			id: renameID...
			source: definition...
			local: registry.attributes...
			external: _providerAttributes...
		}).result...
	}
	for renameID, definition in registry.metrics if definition.deprecated != _|_ {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		(#RenameTarget & {
			kind: "Metric"
			id: renameID...
			source: definition...
			local: registry.metrics...
			external: _renameExternalMetrics...
		}).result...
	}
	for renameID, definition in registry.metric_refinements if definition.deprecated != _|_ {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		(#RenameTarget & {
			kind: "Metric refinement"
			id: renameID...
			source: definition...
			local: {
				registry.metrics...
				for target, candidate in registry.metric_refinements
				if !list.Contains([for name, _ in registry.metrics {
					// TODO(cue-fix): under the old semantics the embedding below closed the
					// enclosing struct when the comprehension fired; it no longer does.
					name...
				}], target) {
					(target): candidate...
				}
			}
			external: _renameExternalMetrics...
		}).result...
	}
	if len(_namedEventRefinementSnapshots) != len(_namedEventRefinementPins) {
		error("named event refinement parent pin and snapshot must be supplied together")
	}
	for input in _namedEventRefinementInputs {
		if len(json.Marshal(input.selected)) > 0 {
			selected_event_refinement_parent: {
				pin: input.pin...
				published: input.snapshot...
			}
		}
	}
	if sourcePublication != _|_ {
		publication: sourcePublication...
	}
	if _pinnedMetricUsesDependencyKernel {
		let requiredOwners = list.Concat([
			_directDependencyURLs,
			[for branch in _metricBranches {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				branch.leaf_schema_url...
			}],
		])
		let missingOwners = [
			for owner in requiredOwners
			if len([for selected in _pinnedMetricDependencySelection.closure if selected == owner {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				selected...
			}]) == 0 {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				owner...
			},
		]
		if len(missingOwners) != 0 {
			error("pinned metric graph supersedes an owner without a qualified payload mapping: \(missingOwners)")
		}
		dependencies: {
			direct: _pinnedMetricDependencySelection.direct...
			closure: _pinnedMetricDependencySelection.closure...
			observed: _pinnedMetricDependencySelection.observed...
		}
	}
	if _pinnedMetricUsesDependencyKernel {
		dependency_symbols: {
			metrics: _pinnedMetricSymbolBindings...
		}
	}
	if _usesEventSelectors {
		dependency_symbols: {
			events: _eventImportBindings...
		}
		dependencies: {
			direct: _eventImportGraph.direct...
			closure: _eventImportGraph.closure...
			observed: _eventImportGraph.observed...
		}
	}
	if _usesMixedRelaySelectors {
		// Do not allow an unqualified legacy dependency lane to contribute
		// signals to this graph or overlap the selectors' namespace.
		if len(_directDependencyURLs) > 0 || len(upgrades) > 0 || len(groupUpgrades) > 0 {
			error("mixed relay selectors cannot combine with other dependency lanes")
		}
		for name, _ in _mixedRelayMetrics {
			if list.Contains([for n, _ in registry.metrics {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				n...
			}], name) {error("duplicate local metric: \(name)")}
		}
		for name, _ in _mixedRelayEvents {
			if list.Contains(_localEventNames, name) {error("duplicate local event: \(name)")}
		}
		dependencies: {
			direct: _mixedRelay.dependency_graph.direct...
			closure: _mixedRelay.dependency_graph.closure...
			observed: _mixedRelay.dependency_graph.observed...
		}
		dependency_symbols: {
			metrics: {for name, entry in _mixedRelayMetrics {
				(name): entry.binding...
			}}
			events: {for name, entry in _mixedRelayEvents {
				(name): entry.binding...
			}}
		}
	}
	if !_usesMixedRelaySelectors && _hasSharedLeafDiamond {
		error("shared-leaf diamond requires matching mixed relay selectors")
	}
	if !_usesMixedRelaySelectors && len([for k, _ in dependencyInputs.mixedRelayCatalogs {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		k...
	}]) > 0 {
		error("mixed relay catalogs require matching mixed relay selectors")
	}
	if _usesVerifiedStagedSpan {
		if _pinnedMetricUsesDependencyKernel || _usesEventSelectors || _usesMixedRelaySelectors || len(_directDependencyURLs) > 0 {
			error("staged span publication cannot combine with another dependency lane")
		}
		if len(_localDefinitions)+len(_declaredGroupIDs)+len(_semanticMetrics)+len(_metricRefinementIDs)+
			len(_semanticSpans)+len(_semanticSpanRefinements)+len(_semanticEvents)+
			len(registry.event_refinements)+len(_semanticEntities)+len(_entityRefinementIDs) > 0 {
			error("staged span publication accepts import-only authoring")
		}
		let staged = _verifiedStagedSpanImport
		let id = staged.binding.symbol.id
		publication: {
			schema_url: staged.graph.root_schema_url...
		}
		dependencies: {
			direct: staged.graph.direct...
			closure: staged.graph.closure...
			observed: staged.graph.observed...
		}
		dependency_symbols: spans: {
			(id): staged.binding...
		}
		if _usesPairedStagedMetric {
			let metric = staged.metric
			if metric.binding.selected_owner != staged.binding.selected_owner {
				error("staged paired symbols must share the exact selected owner")
			}
			dependency_symbols: metrics: {
				(metric.binding.symbol.id): metric.binding...
			}
			metrics: {
				(metric.binding.symbol.id): metric.payload...
			}
			explicit_requirements: metrics: {
				(metric.binding.symbol.id): metric.explicit_requirement...
			}
		}
		span_binding_order: {
			(id): staged.binding_order...
		}
	}
	if _usesStagedBaseSelectors {
		if _pinnedMetricUsesDependencyKernel || _usesEventSelectors || _usesMixedRelaySelectors ||
			_usesVerifiedStagedSpan || len(_directDependencyURLs) > 0 {
			error("staged base selectors cannot combine with another dependency lane")
		}
		if len(_localDefinitions)+len(_declaredGroupIDs)+len(_semanticMetrics)+len(_metricRefinementIDs)+
			len(_semanticSpans)+len(_semanticSpanRefinements)+len(_semanticEvents)+
			len(registry.event_refinements)+len(_semanticEntities)+len(_entityRefinementIDs) > 0 {
			error("staged base selectors accept import-only authoring")
		}
		let source = _verifiedStagedBaseSelectors
		publication: {
			schema_url: source.graph.root_schema_url...
		}
		dependencies: {
			direct: source.graph.direct...
			closure: source.graph.closure...
			observed: source.graph.observed...
		}
		for id, entry in source.metrics {
			metrics: {
				(id): entry.payload...
			}
			explicit_requirements: metrics: {
				(id): entry.explicit_requirement...
			}
			dependency_symbols: metrics: {
				(id): entry.binding...
			}
		}
		for id, entry in source.spans {
			spans: {
				(id): entry.payload...
			}
			explicit_requirements: spans: {
				(id): entry.explicit_requirement...
			}
			dependency_symbols: spans: {
				(id): entry.binding...
			}
			span_binding_order: {
				(id): entry.binding_order...
			}
		}
		if source.events != _|_ {
			for id, entry in source.events {
				events: {
					(id): entry.payload...
				}
				explicit_requirements: events: {
					(id): entry.explicit_requirement...
				}
				dependency_symbols: events: {
					(id): entry.binding...
				}
			}
		}
	}
	if !_usesVerifiedStagedPublicGroup {
		imported_public_attribute_groups?: error("resolved imported public groups require a verified staged proof")
	}
	if _usesVerifiedStagedPublicGroup {
		if _pinnedMetricUsesDependencyKernel || _usesEventSelectors || _usesMixedRelaySelectors ||
			_usesVerifiedStagedSpan || _usesStagedBaseSelectors || len(_directDependencyURLs) > 0 {
			error("verified staged public groups cannot combine with another dependency lane")
		}
		let staged = _verifiedStagedPublicGroupImports[0]
		let id = staged.binding.symbol.id
		if list.Contains(_declaredGroupIDs, id) {
			error("staged imported public group collides with a local declaration: \(id)")
		}
		publication: {
			schema_url: staged.graph.root_schema_url...
		}
		dependencies: {
			direct: staged.graph.direct...
			closure: staged.graph.closure...
			observed: staged.graph.observed...
		}
		// Freeze the witnessed value before it meets the canonical model's
		// constraints. Unification alone permits adding optional metadata.
		let sealed = {(id): json.Unmarshal(json.Marshal(staged.payload))}
		imported_public_attribute_groups: close(sealed)
		if imported_public_attribute_groups != sealed {
			error("resolved public group facts differ from the sealed staged proof")
		}
	}
	if !_pinnedMetricUsesDependencyKernel && !_usesEventSelectors && !_usesMixedRelaySelectors && !_usesVerifiedStagedSpan && !_usesStagedBaseSelectors && !_usesVerifiedStagedPublicGroup {
		dependencies: {
			direct: _attributeOrderedDirect...
			closure: _dependencyURLs...
			observed: {
				if sourcePublication != _|_ {
					(sourcePublication.schema_url): _attributeOrderedDirect...
				}
				for provider in _associationProviders {(provider.schema_url): []}
				for leaf in _attributeLeafPins {
					(leaf): []
					for provider in _providerInputs if provider.schema_url != leaf {(provider.schema_url): [leaf]}
				}
				for provider in _groupProviders {
					if provider.member_schema_url == _|_ {(provider.schema_url): []}
					if provider.member_schema_url != _|_ {
						(provider.schema_url):        [provider.member_schema_url]
						(provider.member_schema_url): []
						for upgrade in groupUpgrades {(upgrade.selected.schema_url): []}
					}
				}
				for input in _namedEventRefinementInputs {(input.pin.schema_url): []}
				for input in _selectedEventParentInputs {
					(input.pin.schema_url):             [input.snapshot.member_schema_url]
					(input.snapshot.member_schema_url): []
					(input.pin.selected_schema_url):    []
				}
				for provider in _effectiveMetricBranches {
					(provider.schema_url): [provider.leaf_schema_url]
					if provider.leaf_observed {(provider.leaf_schema_url): []}
				}
			}
		}
	}
	attributes: {
		local: _localDefinitions
		visible: {
			for key, attr in _effectiveAttributes {
				(key): {
					attr...
					if _attributeOrigins[key] != _|_ {
						provenance: {
							source: _attributeOrigins[key]...
						}
					}
				}
			}
		}
	}
	if len(_declaredGroupIDs) > 0 {
		attribute_groups: _semanticAttributeGroups...
	}
	if len(_orderedMetricNames) > 0 {
		metric_attribute_entries: {
			for metricName in _orderedMetricNames {
				(metricName): registry.metrics[metricName].attribute_entries...
			}
		}
	}
	let orderedSpans = {for name, span in registry.spans
	for k, v in span if k == "attribute_entries" {
		(name): v...
	}}
	if len(orderedSpans) > 0 {span_attribute_entries: orderedSpans}
	let orderedEvents = {for name, event in registry.events
	for k, v in event if k == "attribute_entries" {
		(name): v...
	}}
	if len(orderedEvents) > 0 {event_attribute_entries: orderedEvents}
	if len(_groupProviders) > 0 {
		external_attribute_groups: {
			for provider in _groupProviders {
				(provider.schema_url): {
					(provider.group): provider.attributes...
				}
			}
		}
	}
	metrics: _semanticMetrics
	// NOTE(cue-fix): the __reclose wrapper below may not be needed: it only closes
	// the struct if one of the spread values in it is a closed struct.
	spans: __reclose({
		_semanticSpans...
		if _usesVerifiedStagedSpan {
			let staged = _verifiedStagedSpanImport

			(staged.binding.symbol.id): staged.payload...
		}
	})
	events:   _semanticEvents
	entities: _semanticEntities
	if len(json.Marshal(_associationProviderChecks)) > 0 {
		external_entities: _externalEntityTargets...
	}
	if len(_localEnumKeys) > 0 {
		explicit_enum_values: {
			for key in _localEnumKeys {
				(key): {
					for member in registry.attributes[key].type.members
					for field, item in member if field == "value" {
						(member.id): item...
					}
				}
			}
		}
	}
	for input in _selectedEventParentInputs {
		selected_event_parent: {
			pin: input.pin...
			published: input.snapshot...
			selected: input.selectedParent...
		}
	}
	let spanLinkSources = [for sourceID, span in registry.spans for field, declared in span if field == "links" {{id: sourceID, links: declared}}]
	if len(spanLinkSources) > 0 {
		span_link_declarations: {for entry in spanLinkSources {
			(entry.id): entry.links...
		}}
	}

	explicit_requirements: {
		metrics: _metricSourceRequirements
		spans: {
			for id, item in registry.spans {
				(id): {for k, v in item if k == "requirement_level" {
					(k): v...
				}}
			}
			if _usesVerifiedStagedSpan {
				let staged = _verifiedStagedSpanImport

				(staged.binding.symbol.id): staged.explicit_requirement...
			}
		}
		events: {
			for name, entry in _mixedRelayEvents {
				(name): entry.row.explicit_requirement...
			}
			if _usesEventSelectors && len(json.Marshal(_eventImportChecks)) > 0 {
				for name, _ in _eventImportBindings {
					(name): _eventImportCatalogs[0].events[name].explicit_requirement...
				}
			}
			for id, item in registry.events {
				(id): {for k, v in item if k == "requirement_level" {
					(k): v...
				}}
			}
			for input in _selectedEventParentInputs {
				(input.pin.event): input.snapshot.explicit_requirement...
			}
			for input in _namedEventRefinementInputs {
				(input.pin.id): input.snapshot.explicit_requirement...
			}
		}
		entities: {for id, item in registry.entities {
			(id): {for k, v in item if k == "requirement_level" {
				(k): v...
			}}
		}}
	}
	refinements: {
		if len(_metricRefinementIDs) > 0 {metrics: _semanticMetricRefinements}
		spans: _semanticSpanRefinements
		if len(_entityRefinementIDs) > 0 {entities: _semanticEntityRefinements}
		events: {
			for id, decl in registry.event_refinements {
				(id): {
					parent: decl.ref...
					declaration: decl...
					overrides: list.SortStrings([for k, _ in decl if k != "ref" {
						// TODO(cue-fix): under the old semantics the embedding below closed the
						// enclosing struct when the comprehension fired; it no longer does.
						k...
					}])
					resolved: _semanticEventRefinements[id]...
				}
			}
		}
	}
}

// Compatibility expressions for existing direct CUE callers.
output:       resolvedRegistry.metrics
spanOutput:   resolvedRegistry.spans
eventOutput:  resolvedRegistry.events
entityOutput: resolvedRegistry.entities
eventRefinementOutput: {for id, ref in resolvedRegistry.refinements.events {
	(id): ref.resolved...
}}
metricAssociationTargets: resolvedRegistry.external_entities
