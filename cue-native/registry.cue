// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"list"
	"strconv"
	"strings"
	"struct"
)

#Requirement: "required" | "recommended" | "opt_in" | {
	conditionally_required: string & !=""
}

#ScalarType:             "string" | "int" | "boolean" | "double"
#ArrayType:              "string[]" | "int[]" | "boolean[]" | "double[]"
#PrimitiveAttributeType: #ScalarType | #ArrayType | "any"
#TemplateAttributeType:  "template[string]" | "template[int]" | "template[boolean]" | "template[double]" |
			"template[string[]]" | "template[int[]]" | "template[boolean[]]" | "template[double[]]" | "template[any]"
#NamedAttributeType: #PrimitiveAttributeType | #TemplateAttributeType
#Int64:              int & >=-9223372036854775808 & <=9223372036854775807
#FiniteDouble:       number & >=-1.7976931348623157e308 & <=1.7976931348623157e308
#ExampleAtom:        string | bool | #FiniteDouble

// References defer the element constraint until binding selects the attribute.
#Examples: #ExampleAtom | [...#ExampleAtom] | [...[...#ExampleAtom]]

#ExamplesByType: {
	string: string | [...string]
	int: #Int64 | [...#Int64]
	boolean: bool | [...bool]
	double: #FiniteDouble | [...#FiniteDouble]
	"string[]": [...string] | [...[...string]]
	"int[]": [...#Int64] | [...[...#Int64]]
	"boolean[]": [...bool] | [...[...bool]]
	"double[]": [...#FiniteDouble] | [...[...#FiniteDouble]]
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

// Enum value domains are open: examples need not name a member.
#EnumValue: #ExactScalarValue
#EnumMember: {
	id:          string & !=""
	value?:      #EnumValue
	stability:   "stable" | "development"
	brief?:      string
	note?:       string
	deprecated?: #V2Deprecation
}
#EnumType: {
	members: [...#EnumMember]
	_memberIDs: [for member in members {member.id}] & list.UniqueItems()
}
#AttributeType: #NamedAttributeType | #EnumType

#TypedAttributeExamples: {
	kind:  #ScalarType | #ArrayType
	value: #ExamplesByType[kind]
} | {
	kind:  "any" | #TemplateAttributeType
	value: #WireExample
} | {
	kind: #EnumType
	value: #EnumValue | [...#EnumValue]
}
#ConcreteAttributeType: #NamedAttributeType | {
	#EnumType
	members: [...{#EnumMember, value: #EnumValue}]
}
#ResolveAttributeType: {
	input: #NamedAttributeType
	value: input
} | {
	input: #EnumType
	value: #ConcreteAttributeType & {
		members: [for member in input.members {
			id:        member.id
			value:     *(member.id) | #EnumValue
			stability: member.stability
			for field, val in member if field != "id" && field != "stability" {(field): val}
		}]
	}
}

#Attribute: {
	type:      #AttributeType
	stability: "stable" | "development"
	brief:     string & !=""
	note?:     string
	examples?: (#TypedAttributeExamples & {kind: type}).value
}

#LocalAttribute: {
	#Attribute
	deprecated?: #V2Deprecation
}

#ResolvedAttributeDefinition: {
	#LocalAttribute
	type: #ConcreteAttributeType
}
#NormalizeAttribute: {
	input: #LocalAttribute
	let source = input
	value: #ResolvedAttributeDefinition & {
		type: (#ResolveAttributeType & {input: source.type}).value
		for field, item in source if field != "type" {(field): item}
	}
}

#Reference: {
	requirement_level: #Requirement
	note?:             string
	examples?:         #Examples
}

#Instrument:        "counter" | "updowncounter" | "gauge" | "histogram"
#SignalRequirement: "recommended" | "opt_in"
#SchemaURL:         string & =~"^https?://[^/?#[:space:]]+/([^/?#[:space:]]+/)*[0-9]+\\.[0-9]+\\.[0-9]+$"

// Local association expressions preserve branch order and never bind through
// dependency fallbacks. Resolved leaves have a type rather than a bare name.
#Association: (string & !="") | {one_of: [#Association, ...#Association]} | {all_of: [#Association, ...#Association]}
#Associations: [...#Association]

_declaredEntityTypes: [for entityType, _ in registry.entities {entityType}]
#ResolveAssociation: {
	input: #Association
	value: {
		if (input & string) != _|_ {
			type:    input & string
			_exists: true & list.Contains(_declaredEntityTypes, type)
		}
		if (input & {...}) != _|_ {
			for op, items in (input & {...}) {
				(op): [for child in items {(#ResolveAssociation & {input: child}).value}]
			}
		}
	}
}

#HasAssociations: {
	entity_associations?: #Associations
}

#ResolveAssociations: {
	input: #Associations
	value: [for assoc in input {(#ResolveAssociation & {input: assoc}).value}]
}

#Metric: {
	deprecated?: #V2Deprecation
	#HasAssociations
	instrument:         #Instrument
	unit:               string & !=""
	stability:          "stable" | "development"
	brief:              string & !=""
	requirement_level?: #SignalRequirement
	attributes: [string]: #Reference
}

#SpanKind: "internal" | "client" | "server" | "producer" | "consumer"

#SpanReference: {
	#Reference
	sampling_relevant?: bool
}

#SpanPolicyAnnotations: {
	compatibility?: {policy_exceptions: [...string]}
	stability?: {policy_exceptions: [...string]}
}

#SpanRefinement: {
	ref:          string & !=""
	annotations?: #SpanPolicyAnnotations
}

#Span: {
	deprecated?:  #V2Deprecation
	annotations?: #SpanPolicyAnnotations
	#HasAssociations
	kind: #SpanKind
	name: {note: string & !=""}
	stability:          "stable" | "development"
	brief:              string & !=""
	note?:              string
	requirement_level?: #SignalRequirement
	attributes: [string]: #SpanReference
}

#Event: {
	deprecated?: #V2Deprecation
	#HasAssociations
	stability:          "stable" | "development"
	brief:              string & !=""
	note?:              string
	requirement_level?: #SignalRequirement
	attributes: [string]: #Reference
}

#Entity: {
	deprecated?:        #V2Deprecation
	stability:          "stable" | "development"
	brief:              string & !=""
	note?:              string
	requirement_level?: #SignalRequirement
	identity: [string & !="", ...string & !=""] & list.UniqueItems()
	description: [string]: #Reference
}

#EventRefinement: {
	ref:                  string & !=""
	brief?:               string & !=""
	entity_associations?: #Associations
}

#MetricImport: {
	schema_url:      #SchemaURL
	leaf_schema_url: #SchemaURL
	name:            string & !=""
}
#MetricImportRequest: {
	#MetricImport
	peer_schema_url?: #SchemaURL
}
#UpgradePackage: {
	schema_url: #SchemaURL
	attributes: {[string & !=""]: {visible: bool, definition: #Attribute}}
}
#ReleaseURL: {
	url: #SchemaURL
	let parts = strings.Split(url, "/")
	family: strings.Join(list.Take(parts, len(parts)-1), "/")
	let version = strings.Split(parts[len(parts)-1], ".")
	numbers: [for part in version {strconv.Atoi(part & =~"^(0|[1-9][0-9]*)$") & >=0 & <=18446744073709551615}]
	numbers: [int, int, int]
}
#ImportedMetricAttribute: {
	#Attribute
	type:              #ConcreteAttributeType
	requirement_level: #Requirement
	provenance: {source: #SchemaURL}
}

// Provider-resolved association leaves carry their owner and the exact
// identity found there. This is evidence for an existing binding, not a
// declaration visible to new references authored in the root.
#BoundEntityLeaf: {
	type: string & !=""
	provenance: {source: #SchemaURL}
	identity: [{#Attribute, key: string & !="", type: #ConcreteAttributeType}, ...{#Attribute, key: string & !="", type: #ConcreteAttributeType}]
}
#BoundEntityAssociation: #BoundEntityLeaf |
	{one_of: [#BoundEntityAssociation, ...#BoundEntityAssociation]} |
	{all_of: [#BoundEntityAssociation, ...#BoundEntityAssociation]}
#ProjectBoundAssociation: {
	input: #BoundEntityAssociation
	value: {
		if input.type != _|_ {
			type:       input.type
			provenance: input.provenance
		}
		for op, children in input if op == "one_of" || op == "all_of" {
			(op): [for child in children {(#ProjectBoundAssociation & {input: child}).value}]
		}
	}
	leaves: list.Concat([
		[for field, _ in input if field == "type" {input & #BoundEntityLeaf}],
		for op, children in input if op == "one_of" || op == "all_of" {
			list.Concat([for child in children {(#ProjectBoundAssociation & {input: child}).leaves}])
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
	candidates: {[string & !=""]: {origin: #SchemaURL, metric: #ImportedMetric}}
}
#MetricProvider: {
	#MetricImport
	origin_schema_url?: #SchemaURL
	leaf_observed:      *true | bool
	metric:             #ImportedMetric
}

registry: close({
	attributes: [string]: #LocalAttribute
	metrics: {[string]: #Metric}
	spans: {[string & !=""]: #Span}
	span_refinements: {[string & !=""]: #SpanRefinement}
	events: {[string & !=""]: #Event}
	entities: {[string & !=""]: #Entity}
	event_refinements: {[string & !=""]: #EventRefinement}
	attribute_dependency?:     #SchemaURL
	metric_attribute_upgrade?: #SchemaURL
	metric_import?:            #MetricImportRequest
	metric_selectors?: {
		providers: [#SchemaURL, ...#SchemaURL] & list.UniqueItems()
		patterns: [string & !="", ...string & !=""]
	}
})

// Provider facts are supplied by the local readers; this path does not
// discover remote dependencies or choose compatible versions.
dependencyInputs: close({
	attributeProvider?: close({
		schema_url: #SchemaURL
		attributes: struct.MinFields(1) & {[string & !=""]: #Attribute}
	})
	metricProvider?: #MetricProvider
	metricPeer?:     #MetricProvider
	metricCatalogs: {[string & !=""]: #MetricBranch}
	attributeUpgrade?: {original: #UpgradePackage, selected: #UpgradePackage}
})
_providerInputs: [for k, provider in dependencyInputs if k == "attributeProvider" {provider}]
_metricProviderInputs: [
	for k, provider in dependencyInputs
	if k == "metricProvider" || k == "metricPeer" {provider},
]
_expectedMetricImports: [for k, pin in registry if k == "metric_import" {pin}]
_expectedMetricProviders: list.Concat([
	for pin in _expectedMetricImports {
		[
			{schema_url: pin.schema_url, leaf_schema_url: pin.leaf_schema_url, name: pin.name},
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
_expectedProviderURLs: [for pin in _expectedMetricProviders {pin.schema_url}] & list.UniqueItems()
_observedProviderURLs: [for pin in _observedMetricImports {pin.schema_url}] & list.UniqueItems()
_importPinMatches: true &
	(list.SortStrings(_expectedProviderURLs) == list.SortStrings(_observedProviderURLs)) &
	(len([for pin in _expectedMetricProviders if list.Contains(_observedMetricImports, pin) {1}]) == len(_expectedMetricProviders))
let selections = [for k, request in registry if k == "metric_selectors" {request}]
_metricSelectorPatterns: list.Concat([for request in selections {request.patterns}])
let catalogURLs = list.SortStrings([for url, _ in dependencyInputs.metricCatalogs {url}])
let selectedURLs = list.SortStrings(list.Concat([for request in selections {request.providers}]))
_catalogPinsMatch: true & (catalogURLs == selectedURLs)
_dependencyMode:   false & (
			(len(_providerInputs) > 0 && (len(_expectedMetricProviders) > 0 || len(selections) > 0)) ||
	(len(_expectedMetricProviders) > 0 && len(selections) > 0))
_catalogChecks: [
	for url, branch in dependencyInputs.metricCatalogs {
		{
			pin: url & branch.schema_url & !=branch.leaf_schema_url
			candidates: [for _, c in branch.candidates {
				true & list.Contains([url, branch.leaf_schema_url], c.origin)
			}]
			useOrigins: [for _, c in branch.candidates for _, attr in c.metric.attributes {
				true & list.Contains([url, branch.leaf_schema_url], attr.provenance.source)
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
	} {name}])
}
_metricGlobMatches: [...[...string]]
if len(_metricSelectorPatterns) == 0 {_metricGlobMatches: []}
_selectorMatchCount: len(_metricSelectorPatterns) & len(_metricGlobMatches)
_selectedMetricNames: {
	for row in _metricGlobMatches for name in row {(name): true}
}
unmatchedMetricSelectors: [
	for i, pattern in _metricSelectorPatterns if len(_metricGlobMatches[i]) == 0 {pattern}
]
_metricBranches: [
	for provider in _metricProviderInputs {{schema_url: provider.schema_url, leaf_schema_url: provider.leaf_schema_url, leaf_observed: provider.leaf_observed}},
	for _, branch in dependencyInputs.metricCatalogs {{schema_url: branch.schema_url, leaf_schema_url: branch.leaf_schema_url, leaf_observed: true}},
]
// One already-staged compatible version pair on a single observed branch.
// The root requests the newer URL directly; the branch pinned the original.
let upgrades = [for k, v in dependencyInputs if k == "attributeUpgrade" {v}]
let expectedUpgrades = [for k, v in registry if k == "metric_attribute_upgrade" {v}]
let selectedUpgradeURLs = [for u in upgrades {u.selected.schema_url}]
_upgradePinsMatch: true & (selectedUpgradeURLs == expectedUpgrades)
_upgradeTopology: [
	for u in upgrades {
		{
			let original = (#ReleaseURL & {url: u.original.schema_url})
			let selected = (#ReleaseURL & {url: u.selected.schema_url})
			branchCount:      1 & len(_metricBranches)
			catalogCount:     1 & len(selections)
			originalLeaf:     u.original.schema_url & _metricBranches[0].leaf_schema_url
			distinctBranch:   false & (_metricBranches[0].schema_url == selected.url)
			observedOriginal: true & _metricBranches[0].leaf_observed
			sameFamily:       original.family & selected.family
			sameMajor:        original.numbers[0] & selected.numbers[0]
			higherVersion:    true & (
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
			if len(upgrades) == 0 {leaf_schema_url: branch.leaf_schema_url}
			for u in upgrades {leaf_schema_url: u.selected.schema_url}
		}
	},
]

_importChecks: [
	for provider in _metricProviderInputs {
		{
			uniqueProvider: true & (provider.schema_url != provider.leaf_schema_url)
			uniqueName: false & list.Contains([for name, _ in registry.metrics {name}], provider.name)
			for k, url in provider if k == "origin_schema_url" {
				originIsInBranch: true & list.Contains([provider.schema_url, provider.leaf_schema_url], url)
			}
			useOrigins: [
				for _, attribute in provider.metric.attributes {
					true & list.Contains([provider.schema_url, provider.leaf_schema_url], attribute.provenance.source)
				},
			]
		}
	},
]
_offlineImportChecks: [
	for provider in _metricProviderInputs if !provider.leaf_observed {{
		metricOwnedByMiddle: [
			for field, url in provider if field == "origin_schema_url" {provider.schema_url & url},
		]
		attributesOwnedByMiddle: [
			for _, attr in provider.metric.attributes {provider.schema_url & attr.provenance.source},
		]
	}},
]
_directDependencyURLs: list.SortStrings(list.Concat([_providerURLs, _expectedProviderURLs, catalogURLs, selectedUpgradeURLs]))
_dependencyURLSet: {
	for url in _directDependencyURLs {(url): true}
	for provider in _effectiveMetricBranches {(provider.leaf_schema_url): true}
}
_dependencyURLs: list.SortStrings([for url, _ in _dependencyURLSet {url}])

_metricCandidates: [
	for provider in _metricProviderInputs {
		{
			name: provider.name
			allowed_origins: [provider.schema_url, provider.leaf_schema_url]
			origin: *provider.schema_url | #SchemaURL
			for k, url in provider if k == "origin_schema_url" {origin: url}
			metric: provider.metric
		}
	},
	for _, branch in dependencyInputs.metricCatalogs
	for metricName, candidate in branch.candidates
	if list.Contains([for selected, _ in _selectedMetricNames {selected}], metricName) {
		{name: metricName, origin: candidate.origin, metric: candidate.metric, allowed_origins: [branch.schema_url, branch.leaf_schema_url]}
	},
]
// Group by canonical name only after accounting for each selector. Two paths
// to the same owner must carry identical resolved payloads.
_importedMetricNames: list.SortStrings([for name, _ in {
	for candidate in _metricCandidates {(candidate.name): true}
} {name}])
_importedMetrics: [
	for name in _importedMetricNames {
		[for candidate in _metricCandidates if candidate.name == name {candidate}][0]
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
_catalogNoLocalCollision: {
	for name, _ in _selectedMetricNames {
		(name): false & list.Contains([for local, _ in registry.metrics {local}], name)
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
		for field in ["brief", "note", "examples"] {
			let originalField = {for k, v in inherited if k == field {(k): v}}
			let useField = {for k, v in use if k == field {(k): v}}
			if originalField != useField {useField}
			if originalField == useField {
				for k, v in replacement if k == field {(k): v}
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
			original: true & u.original.attributes[attrKey].visible
			selected: true & u.selected.attributes[attrKey].visible
		}
	}
}
_upgradeMetricOwner: [
	for u in upgrades for metric in _importedMetrics {
		false & (metric.origin == u.original.schema_url)
	},
]
_upgradeEntityAssociations: [
	for _ in upgrades for metric in _importedMetrics
	for field, refs in metric.metric if field == "entity_associations" {
		0 & len(refs)
	},
]
_metricAssociationLeaves: {
	for metric in _importedMetrics {
		(metric.name): list.Concat([
			for field, refs in metric.metric if field == "entity_associations" {
				list.Concat([for ref in refs {(#ProjectBoundAssociation & {input: ref}).leaves}])
			},
		])
	}
}
_importedAssociationOriginChecks: [
	for provider in _metricCandidates
	for field, refs in provider.metric if field == "entity_associations"
	for ref in refs for leaf in (#ProjectBoundAssociation & {input: ref}).leaves {
		true & list.Contains(provider.allowed_origins, leaf.provenance.source)
	},
]

// Lookups are indexed by the leaf's resolved identity, not by the root's
// entity type. No fallback to a local entity or to a re-export is implied.
_externalEntityTargets: {
	for _, leaves in _metricAssociationLeaves for leaf in leaves {
		(leaf.provenance.source): (leaf.type): {type: leaf.type, identity: leaf.identity}
	}
}

_effectiveImportedMetrics: [
	for row in _importedMetrics {
		{
			name:   row.name
			origin: row.origin
			metric: {
				for k, value in row.metric if k != "attributes" {(k): value}
				attributes: {
					for attrKey, attr in row.metric.attributes {
						if len(upgrades) == 0 {(attrKey): attr}
						for u in upgrades {
							if attr.provenance.source != u.original.schema_url {(attrKey): attr}
							if attr.provenance.source == u.original.schema_url {
								(attrKey): (#RebindMetricAttribute & {
									key: attrKey, use: attr, original: u.original, selected: u.selected
								}).value
							}
						}
					}
				}
			}
		}
	},
]

_metricSourceRequirements: {
	for name, metric in registry.metrics {
		(name): {for k, v in metric if k == "requirement_level" {(k): v}}
	}
	for provider in _importedMetrics {
		(provider.name): {for k, v in provider.metric if k == "requirement_level" {(k): v}}
	}
}
_expectedProviders: [for k, url in registry if k == "attribute_dependency" {url}]
_providerURLs: [for provider in _providerInputs {provider.schema_url}]
_providerMatches: true & (_expectedProviders == _providerURLs)

_requiredSignals: [string, ...string] & list.Concat([
	[for id, _ in registry.entities {id}],
	[for id, _ in registry.metrics {id}],
	[for id, _ in registry.events {id}],
	[for id, _ in registry.spans {id}],
	[for candidate in _importedMetrics {candidate.name}],
	_metricSelectorPatterns,
])

_localAttributeKeys: [for key, _ in registry.attributes {key}]
_providerAttributes: {
	for provider in _providerInputs for key, value in provider.attributes {
		(key): value
	}
}
_providerNoShadowing: {
	for key, _ in _providerAttributes {(key): false & list.Contains(_localAttributeKeys, key)}
}
_localDefinitions: {
	for key, attr in registry.attributes {
		(key): (#NormalizeAttribute & {input: attr}).value
	}
}
_effectiveAttributes: {
	_localDefinitions
	for key, attr in _providerAttributes {
		(key): (#NormalizeAttribute & {input: attr}).value
	}
}
_attributeOrigins: {
	for provider in _providerInputs for key, _ in provider.attributes {
		(key): provider.schema_url
	}
}

// Check actual declarations; a pattern alone can provide an incomplete
// attribute when evaluating an index into a closed registry.
_declaredAttributeKeys: [for key, _ in _effectiveAttributes {key}]
_declaredReferences: {
	for kind, signals in {metrics: registry.metrics, spans: registry.spans, events: registry.events} {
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
	let names = [for name, _ in registry.events {name}]
	for id, ref in registry.event_refinements {
		(id): {
			parent:   true & list.Contains(names, ref.ref)
			distinct: true & !list.Contains(names, id)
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
		brief:     base.brief
		if list.Contains([for name, _ in _attributeOrigins {name}], key) {
			provenance: source: _attributeOrigins[key]
		}
		requirement_level: ref.requirement_level
		for k, v in base if k == "deprecated" {(k): v}
		if ref.note != _|_ {note: ref.note}
		if ref.note == _|_ && base.note != _|_ {note: base.note}
		if ref.examples != _|_ {examples: ref.examples}
		if ref.examples == _|_ && base.examples != _|_ {examples: base.examples}
		examples?: (#TypedAttributeExamples & {kind: base.type}).value
	}
}

_semanticMetrics: {
	for provider in _effectiveImportedMetrics {
		(provider.name): {
			name: provider.name
			provenance: source: provider.origin
			requirement_level: *"recommended" | #SignalRequirement
			for k, v in provider.metric if k != "entity_associations" {(k): v}
			for k, refs in provider.metric if k == "entity_associations" {
				entity_associations: [for ref in refs {(#ProjectBoundAssociation & {input: ref}).value}]
			}
		}
	}
	for metricName, metric in registry.metrics {
		(metricName): {
			name:       metricName
			instrument: metric.instrument
			unit:       metric.unit
			stability:  metric.stability
			brief:      metric.brief
			for k, v in metric if k == "deprecated" {(k): v}
			for k, refs in metric if k == "entity_associations" {
				entity_associations: (#ResolveAssociations & {input: refs}).value
			}
			if metric.requirement_level != _|_ {
				requirement_level: metric.requirement_level
			}
			if metric.requirement_level == _|_ {
				requirement_level: "recommended"
			}
			attributes: {
				for attributeKey, use in metric.attributes {
					(attributeKey): (#ResolveAttribute & {base: _effectiveAttributes[attributeKey], key: attributeKey, ref: use}).value
				}
			}
		}
	}
}

_semanticSpans: {
	for spanType, span in registry.spans {
		(spanType): {
			type: spanType
			for k, v in span if !list.Contains(["attributes", "requirement_level", "entity_associations"], k) {(k): v}
			requirement_level: *"recommended" | #SignalRequirement
			for k, v in span if k == "requirement_level" {(k): v}
			for k, refs in span if k == "entity_associations" {
				entity_associations: (#ResolveAssociations & {input: refs}).value
			}
			attributes: {
				for attributeKey, use in span.attributes {
					(attributeKey): {
						(#ResolveAttribute & {
							base: _effectiveAttributes[attributeKey]
							key:  attributeKey
							ref: {for k, v in use if k != "sampling_relevant" {(k): v}}
						}).value
						for k, v in use if k == "sampling_relevant" {(k): v}
					}
				}
			}
		}
	}
}

_semanticEvents: {
	for eventName, event in registry.events {
		(eventName): {
			name: eventName
			for k, v in event if !list.Contains(["attributes", "requirement_level", "entity_associations"], k) {(k): v}
			requirement_level: *"recommended" | #SignalRequirement
			for k, v in event if k == "requirement_level" {(k): v}
			for k, refs in event if k == "entity_associations" {
				entity_associations: (#ResolveAssociations & {input: refs}).value
			}
			attributes: {
				for attributeKey, use in event.attributes {
					(attributeKey): (#ResolveAttribute & {base: _effectiveAttributes[attributeKey], key: attributeKey, ref: use}).value
				}
			}
		}
	}
}

_semanticEntities: {
	for entityType, entity in registry.entities {
		(entityType): {
			type: entityType
			for k, v in entity if !list.Contains(["identity", "description", "requirement_level"], k) {(k): v}
			requirement_level: *"recommended" | #SignalRequirement
			for k, v in entity if k == "requirement_level" {(k): v}
			identity: [for attributeKey in list.SortStrings(entity.identity) {{key: attributeKey, _localDefinitions[attributeKey]}}]
			description: {
				for attributeKey, use in entity.description {
					(attributeKey): (#ResolveAttribute & {base: _effectiveAttributes[attributeKey], key: attributeKey, ref: use}).value
				}
			}
		}
	}
}

#EventRefinementProjection: {
	base: {...}
	input: #EventRefinement
	let fields = [for k, _ in input {k}]
	value: {
		for k, v in base if !list.Contains(fields, k) {(k): v}
		for k, v in input if k == "brief" {(k): v}

		// Iterate supplied fields rather than testing list length. An explicit
		// empty expression replaces the base; only omission inherits it.
		for k, refs in input if k == "entity_associations" {
			entity_associations: (#ResolveAssociations & {input: refs}).value
		}
	}
}

_semanticEventRefinements: {
	for id, refinement in registry.event_refinements {
		(id): (#EventRefinementProjection & {base: _semanticEvents[refinement.ref], input: refinement}).value
	}
}

// Local annotation-only refinements inherit the span and replace only the
// explicitly supplied policy-exception lists, per annotation namespace.
_normalizedSpanRefinements: {
	for raw, refinement in registry.span_refinements {
		let id = strings.TrimPrefix(raw, "span.")
		(id): {
			sourceID:  raw
			_nonEmpty: id & !=""
			parent:    string
			let names = [for name, _ in registry.spans {name}]
			if list.Contains(names, refinement.ref) {parent: refinement.ref}
			if !list.Contains(names, refinement.ref) {parent: strings.TrimPrefix(refinement.ref, "span.")}
			_parentExists: true & list.Contains(names, parent)
			_distinct:     false & list.Contains(names, id)
			let base = _semanticSpans[parent]
			let annotationNames = [for field, value in refinement if field == "annotations" for k, _ in value {k}]
			annotations: {
				for field, value in base if field == "annotations" for k, v in value if !list.Contains(annotationNames, k) {(k): v}
				for field, value in refinement if field == "annotations" for k, v in value {(k): v}
			}
		}
	}
}

listBaselineSpanTypes: list.SortStrings([for name, _ in resolvedRegistry.spans {name}])

// Shared semantic contract. Source references above resolve once into
// this graph; wire indices, template contexts and diagnostics are projections.
#ResolvedAssociation: {
	type: string & !=""
	provenance?: {source: #SchemaURL}
} | {one_of: [#ResolvedAssociation, ...#ResolvedAssociation]} |
	{all_of: [#ResolvedAssociation, ...#ResolvedAssociation]}

#ResolvedAttributeUse: {
	#ResolvedAttributeDefinition
	requirement_level: #Requirement
	provenance?: {source: #SchemaURL}
}

#ResolvedIdentityComponent: {
	#ResolvedAttributeDefinition
	key: string & !=""
}

#ResolvedSignal: {
	stability:         "stable" | "development"
	brief:             string & !=""
	requirement_level: #SignalRequirement
	deprecated?:       #V2Deprecation
}

#ResolvedMetric: {
	#ResolvedSignal
	name:       string
	instrument: #Instrument
	unit:       string & !=""
	provenance?: {source: #SchemaURL}
	entity_associations?: [...#ResolvedAssociation]
	attributes: [string]: #ResolvedAttributeUse
}

#ResolvedSpan: {
	#ResolvedSignal
	type: string & !=""
	kind: #SpanKind
	name: {note: string & !=""}
	note?:        string
	annotations?: #SpanPolicyAnnotations
	entity_associations?: [...#ResolvedAssociation]
	attributes: [string]: {
		#ResolvedAttributeUse
		sampling_relevant?: bool
	}
}

#ResolvedEvent: {
	#ResolvedSignal
	name:  string & !=""
	note?: string
	entity_associations?: [...#ResolvedAssociation]
	attributes: [string]: #ResolvedAttributeUse
}

#ResolvedEntity: {
	#ResolvedSignal
	type:  string & !=""
	note?: string
	identity: [#ResolvedIdentityComponent, ...#ResolvedIdentityComponent]
	description: [string]: #ResolvedAttributeUse
}

#Publication: {
	schema_url:   #SchemaURL
	stability?:   "stable" | "development"
	description?: string
}
publication?: #Publication

#ResolvedRegistry: {
	model_version: "weaver.cue/resolved/1"
	publication?:  #Publication
	dependencies: {
		direct: [...#SchemaURL] & list.UniqueItems()
		closure: [...#SchemaURL] & list.UniqueItems()
		observed: [#SchemaURL]: [...#SchemaURL] & list.UniqueItems()
	}
	attributes: {
		local: [string]: #ResolvedAttributeDefinition
		visible: [string]: {
			#ResolvedAttributeDefinition
			provenance?: {source: #SchemaURL}
		}
	}
	metrics: [ID=string]: {#ResolvedMetric, name: ID}
	spans: [ID=string]: {#ResolvedSpan, type: ID}
	events: [ID=string]: {#ResolvedEvent, name: ID}
	entities: [ID=string]: {#ResolvedEntity, type: ID}
	external_entities: [#SchemaURL]: [ID=string]: {
		type: ID
		identity: [#ResolvedIdentityComponent, ...#ResolvedIdentityComponent]
	}
	// Only authored definitions have reliable member value-presence data.
	explicit_enum_values?: [string]: [string]: #EnumValue
	// Presence is distinct from the effective (possibly defaulted) policy input.
	explicit_requirements: {
		metrics: [string]: {requirement_level?: #SignalRequirement}
		spans: [string]: {requirement_level?: #SignalRequirement}
		events: [string]: {requirement_level?: #SignalRequirement}
		entities: [string]: {requirement_level?: #SignalRequirement}
	}
	refinements: {
		spans: [string]: {
			sourceID: string
			parent:   string
			resolved: #ResolvedSpan
		}
		events: [string]: {
			parent: string
			overrides: [...("brief" | "entity_associations")] & list.UniqueItems()
			resolved: #ResolvedEvent
		}
	}
}

let sourcePublication = publication
_localEnumKeys: [for key, attr in registry.attributes if attr.type.members != _|_ {key}]

resolvedRegistry: #ResolvedRegistry & {
	if sourcePublication != _|_ {
		publication: sourcePublication
	}
	dependencies: {
		direct:  _directDependencyURLs
		closure: _dependencyURLs
		observed: {
			if sourcePublication != _|_ {
				(sourcePublication.schema_url): _directDependencyURLs
			}
			for provider in _effectiveMetricBranches {
				(provider.schema_url): [provider.leaf_schema_url]
				if provider.leaf_observed {(provider.leaf_schema_url): []}
			}
		}
	}
	attributes: {
		local: _localDefinitions
		visible: {
			for key, attr in _effectiveAttributes {
				(key): {
					attr
					if _attributeOrigins[key] != _|_ {
						provenance: source: _attributeOrigins[key]
					}
				}
			}
		}
	}
	metrics:           _semanticMetrics
	spans:             _semanticSpans
	events:            _semanticEvents
	entities:          _semanticEntities
	external_entities: _externalEntityTargets
	if len(_localEnumKeys) > 0 {
		explicit_enum_values: {
			for key in _localEnumKeys {
				(key): {
					for member in registry.attributes[key].type.members
					for field, item in member if field == "value" {(member.id): item}
				}
			}
		}
	}
	explicit_requirements: {
		metrics: _metricSourceRequirements
		spans: {for id, item in registry.spans {(id): {for k, v in item if k == "requirement_level" {(k): v}}}}
		events: {for id, item in registry.events {(id): {for k, v in item if k == "requirement_level" {(k): v}}}}
		entities: {for id, item in registry.entities {(id): {for k, v in item if k == "requirement_level" {(k): v}}}}
	}
	refinements: {
		spans: {
			for id, ref in _normalizedSpanRefinements {
				(id): {
					sourceID: ref.sourceID
					parent:   ref.parent
					resolved: {
						for field, value in _semanticSpans[ref.parent] if field != "annotations" {(field): value}
						if len(ref.annotations) > 0 {annotations: ref.annotations}
					}
				}
			}
		}
		events: {
			for id, decl in registry.event_refinements {
				(id): {
					parent: decl.ref
					overrides: list.SortStrings([for k, _ in decl if k != "ref" {k}])
					resolved: _semanticEventRefinements[id]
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
eventRefinementOutput: {for id, ref in resolvedRegistry.refinements.events {(id): ref.resolved}}
metricAssociationTargets: resolvedRegistry.external_entities
