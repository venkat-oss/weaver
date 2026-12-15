@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"encoding/json"
	"list"
	"strings"
)

// A deliberately bounded CUE policy contract. There is no Rego interpreter or
// implicit translation of Weaver's policy filters on this path.
#MetricFindingException: {
	id:          "forbidden_required_metric_attribute"
	signal_type: "metric"
	// Omission keeps the whole-signal exception; a context scopes it to one attribute.
	context?: {attr: string & !=""}
} & ({
	signal_name: string & !=""
} | {
	signal_names: [string & !="", ...(string & !="")]
})

// One bounded selector reads effective metric bindings, not raw authored refs.
#PolicyMetricBindingSelector: {
	kind:        "metric_binding"
	attribute:   string & !=""
	requirement: "required" | "recommended"
	instrument?: #Instrument
	metric_name?: string & !=""
}
#SchemaPublicationSelector: {
	kind:       "schema_publication"
	schema_url: #SchemaURL
}
#PolicyExternalEntityStabilitySelector: {
	kind:  "stable_metric_external_entity"
	owner: #SchemaURL
}
// Match only a concrete base span selected by the dependency resolver. Its
// exact selected owner is distinct from an authored or encounter-time URL.
#PolicySpanSamplingState: "absent" | "explicit_false" | "explicit_true"
#PolicySpanSamplingSelector: {
	kind:      "span_sampling"
	owner:     #SchemaURL
	span_type: string & !=""
	attribute: string & !=""
	state:     #PolicySpanSamplingState
}
#PolicySpanSamplingFact: {
	binding: #ResolvedAttributeUse
	state: #PolicySpanSamplingState
	if binding.sampling_relevant == _|_ {state: "absent"}
	if binding.sampling_relevant != _|_ {
		if binding.sampling_relevant == false {state: "explicit_false"}
		if binding.sampling_relevant == true {state: "explicit_true"}
	}
}
#PolicyRuleID: string & =~"^[a-z][a-z0-9_.-]*$"
#DeclarativePostResolutionRule: {
	select: #PolicyMetricBindingSelector | #SchemaPublicationSelector | #PolicyExternalEntityStabilitySelector | #PolicySpanSamplingSelector
	diagnostic: {
		level:   "violation"
		message: string & !=""
	}
}
packagePolicy: close({
	rules: close({[#PolicyRuleID]: #DeclarativePostResolutionRule})
	forbidden_required_metric_attributes: {[string]: true}
	span_retained_compatibility: *false | bool
	signal_binding_stability:    *false | bool
	enum_member_stability:       *false | bool
	deprecation_renames:          *false | bool
	metric_brief_period:         *false | bool
	metric_namespace_collisions: *false | bool
	attribute_namespace_collisions: *false | bool
	signal_constant_collisions: *false | bool
	attribute_constant_collisions: *false | bool
	enum_member_collisions: *false | bool
	name_format: *false | bool
	complex_attribute_usage: *false | bool
	unbounded_attributes: *false | bool
	reference_attributes: *false | bool
	span_removals:               *false | bool
	metric_shape_changes:        *false | bool
	metric_removals:             *false | bool
	metric_stability_changes:    *false | bool
	legacy_stable_metric_binding_comparison: *false | bool
	metric_binding_additions:    *false | bool
	event_binding_removals:      *false | bool
	event_removals:              *false | bool
	event_stability_changes:     *false | bool
	attribute_type_changes:      *false | bool
	attribute_compatibility:     *false | bool
	entity_compatibility: *false | bool
	attribute_group_compatibility: *false | bool
	exclude: *[] | [...#MetricFindingException]
})

// Compile the globs over the signal names of this immutable CUE snapshot.
policyNameGlobInput: {
	names: list.SortStrings([for name, _ in resolvedRegistry.metrics {name}])
	rules: [
		for ordinal, exception in packagePolicy.exclude
		if exception.signal_names != _|_ {
			index:    "\(ordinal)"
			patterns: exception.signal_names
		},
	]
}
_policyNameGlobProof: [string]: {
	patterns: [string & !="", ...(string & !="")]
	names: [...string] & list.UniqueItems()
}
_policyNameGlobReady: true & (
	list.SortStrings([for _, rule in policyNameGlobInput.rules {rule.index}]) ==
	list.SortStrings([for i, _ in _policyNameGlobProof {i}]))
_policyNameGlobBound: true & (len([
	for rule in policyNameGlobInput.rules
	let result = _policyNameGlobProof[rule.index]
	if result.patterns != rule.patterns {rule.index},
]) == 0 && len([
	for _, result in _policyNameGlobProof
	for name in result.names
	if !list.Contains(policyNameGlobInput.names, name) {name},
]) == 0)

// Set by the check host after independently validating the baseline snapshot.
_policyBaselineFacts?: #PolicyBaselineFacts
requiredPolicyBaselineRules: [
	if packagePolicy.span_removals {"span_removals"},
	if packagePolicy.span_retained_compatibility {"span_retained_compatibility"},
	if packagePolicy.metric_shape_changes {"metric_shape_changes"},
	if packagePolicy.metric_removals {"metric_removals"},
	if packagePolicy.metric_stability_changes {"metric_stability_changes"},
	if packagePolicy.legacy_stable_metric_binding_comparison {"legacy_stable_metric_binding_comparison"},
	if packagePolicy.metric_binding_additions {"metric_binding_additions"},
	if packagePolicy.attribute_type_changes {"attribute_type_changes"},
	if packagePolicy.attribute_compatibility {"attribute_compatibility"},
	if packagePolicy.entity_compatibility {"entity_compatibility"},
	if packagePolicy.attribute_group_compatibility {"attribute_group_compatibility"},
	if packagePolicy.event_binding_removals {"event_binding_removals"},
	if packagePolicy.event_removals {"event_removals"},
	if packagePolicy.event_stability_changes {"event_stability_changes"},
]
policyPreflight: {
	glob_input:              policyNameGlobInput
	required_baseline_rules: requiredPolicyBaselineRules
}
_policy_has_enabled_rules: true & (len(packagePolicy.forbidden_required_metric_attributes) > 0 ||
	len(packagePolicy.rules) > 0 ||
	len(requiredPolicyBaselineRules) != 0 ||
	packagePolicy.signal_constant_collisions || packagePolicy.attribute_constant_collisions || packagePolicy.enum_member_collisions ||
	packagePolicy.unbounded_attributes || packagePolicy.reference_attributes ||
	packagePolicy.name_format || packagePolicy.complex_attribute_usage ||
	packagePolicy.metric_brief_period || packagePolicy.metric_namespace_collisions ||
	packagePolicy.attribute_namespace_collisions ||
				packagePolicy.signal_binding_stability || packagePolicy.enum_member_stability || packagePolicy.deprecation_renames)
_policy_requires_CUE_baseline: true & (len(requiredPolicyBaselineRules) == 0 || _policyBaselineFacts != _|_)

_rawPackageFindings: [
	for m in materialized.metrics
	for a in m.attributes
	if a.requirement_level == "required"
	if packagePolicy.forbidden_required_metric_attributes[a.key] != _|_ {
		{
			id:          "forbidden_required_metric_attribute"
			signal_type: "metric"
			signal_name: m.name
			level:       "violation"
			message:     "This attribute must not be required."
			context: attr: a.key
		}
	},
]
_spanRemovalExceptions: [
	for id, r in resolvedRegistry.refinements.spans
	if r.resolved.annotations.compatibility != _|_
	if list.Contains(r.resolved.annotations.compatibility.policy_exceptions, "span_missing") {id},
]
_spanRemovalFindings: [
	if packagePolicy.span_removals
	for span in _policyBaselineFacts.span_types
	if !list.Contains([for name, _ in resolvedRegistry.spans {name}], span)
	if !list.Contains(_spanRemovalExceptions, span)
	if !list.Contains(_spanRemovalExceptions, "span."+span) {
		id: "compatibility_span_missing"
		context: {}
		message:     "Span '\(span)' no longer exists in semantic conventions"
		level:       "violation"
		signal_type: "span"
		signal_name: span
	},
]

_spanRetainedCompatibilityFindings: list.Concat([
	if packagePolicy.span_retained_compatibility
	let current = (#ProjectPolicySpanFacts & {input: resolvedRegistry.spans}).value
	for name in list.SortStrings([for key, _ in _policyBaselineFacts.spans {key}])
	let prior = _policyBaselineFacts.spans[name]
	if prior.stability == "stable"
	if current[name] != _|_
	let after = current[name]
	let missing = [for key in prior.binding_keys if !list.Contains(after.binding_keys, key) {key}] {
		[
			if after.kind != prior.kind {
				id: "compatibility_span_changed_kind"
				context: {previous: prior.kind, current: after.kind}
				message:     "Span '\(name)' cannot change kind (was '\(prior.kind)', now '\(after.kind)')."
				level:       "violation"
				signal_type: "span"
				signal_name: name
			},
			if after.stability != "stable" {
				id: "compatibility_span_changed_stability"
				context: {}
				message:     "Span '\(name)' cannot change from stable"
				level:       "violation"
				signal_type: "span"
				signal_name: name
			},
			if len(missing) > 0 {
				let formatted = strings.Join([for key in missing {json.Marshal(key)}], ", ")
				id: "compatibility_span_dropped_attributes"
				context: missing_attributes: missing
				message:     "Span '\(name)' cannot remove stable attributes (missing '{\(formatted)}')"
				level:       "violation"
				signal_type: "span"
				signal_name: name
			},
		]
	},
])

#MetricRemovalException: {
	input: #ResolvedMetric
	value: len([
		for field, annotations in input if field == "annotations"
		for namespace, body in annotations if namespace == "compatibility"
		for key, entries in body if key == "policy_exceptions"
		if list.Contains(entries, "metric_missing") {true},
	]) > 0
}
_metricRemovalExceptions: list.Concat([[
	for name, metric in resolvedRegistry.metrics
	if (#MetricRemovalException & {input: metric}).value {name},
], [
	for field, refinements in resolvedRegistry.refinements if field == "metrics"
	for id, refinement in refinements
	if (#MetricRemovalException & {input: refinement.resolved}).value {id},
]])
_currentMetricNames: [for name, _ in resolvedRegistry.metrics {name}]
_metricRemovalFindings: [
	if packagePolicy.metric_removals
	for name in list.SortStrings([for key, _ in _policyBaselineFacts.metrics {key}])
	if !list.Contains(_currentMetricNames, name)
	if !list.Contains(_metricRemovalExceptions, name)
	if !list.Contains(_metricRemovalExceptions, "metric."+name) {
		id: "compatibility_metric_missing"
		context: {}
		message:     "Metric '\(name)' no longer exists in semantic conventions"
		level:       "violation"
		signal_type: "metric"
		signal_name: name
	},
]

_metricStabilityFindings: [
	if packagePolicy.metric_stability_changes
	for name in list.SortStrings([for key, _ in _policyBaselineFacts.metrics {key}])
	if _policyBaselineFacts.metrics[name].stability == "stable"
	if list.Contains(_currentMetricNames, name)
	if resolvedRegistry.metrics[name].stability != "stable" {
		id: "compatibility_metric_changed_stability"
		context: {}
		message:     "Metric '\(name)' cannot change from stable"
		level:       "violation"
		signal_type: "metric"
		signal_name: name
	},
]

_metricShapeFindings: list.Concat([
	if packagePolicy.metric_shape_changes
	for name, previous in _policyBaselineFacts.metrics
	if previous.stability == "stable"
	if list.Contains(_currentMetricNames, name)
	let current = resolvedRegistry.metrics[name] {
		[
			if previous.unit != current.unit {
				id: "compatibility_metric_changed_unit"
				context: {
					previous_unit: previous.unit
					current_unit:  current.unit
				}
				message:     "Metric '\(name)' cannot change unit (was '\(previous.unit)', now: '\(current.unit)')"
				level:       "violation"
				signal_type: "metric"
				signal_name: name
			},
			if previous.instrument != current.instrument {
				id: "compatibility_metric_changed_instrument"
				context: {
					previous_instrument: previous.instrument
					current_instrument:  current.instrument
				}
				message:     "Metric '\(name)' cannot change instrument (was '\(previous.instrument)', now: '\(current.instrument)')"
				level:       "violation"
				signal_type: "metric"
				signal_name: name
			},
		]
	},
])

// Compatibility with the stock Weaver V2 custom baseline example. It
// compares retained same-name metrics only and protects effective stable
// attributes. Preserve the legacy diagnostic envelope as well as the denial.
_legacyStableMetricBindingFindings: [
	if packagePolicy.legacy_stable_metric_binding_comparison
	for name in list.SortStrings([for key, _ in _policyBaselineFacts.metrics {key}])
	if resolvedRegistry.metrics[name] != _|_
	let after = (#MetricStableBindings & {input: resolvedRegistry.metrics[name]}).keys
	let missing = [for key in _policyBaselineFacts.metrics[name].stable_bindings if !list.Contains(after, key) {key}]
	if len(missing) > 0
	let rendered = "{" + strings.Join([for key in missing {json.Marshal(key)}], ", ") + "}"
	let description = "Metric '\(name)' cannot change required/recommended attributes (missing '\(rendered)')" {
		id: "semconv_attribute"
		level: "violation"
		message: "id=\(description), category=attribute, group=, attr="
		context: {id: description, category: "attribute", group: "", attr: ""}
	},
]

_metricBindingAdditionFindings: [
	if packagePolicy.metric_binding_additions
	for name in list.SortStrings([for key, _ in _policyBaselineFacts.metrics {key}])
	let previous = _policyBaselineFacts.metrics[name]
	if previous.stability == "stable"
	if list.Contains(_currentMetricNames, name)
	let current = (#MetricNonOptInBindings & {input: resolvedRegistry.metrics[name]}).keys
	let additions = [for key in current if !list.Contains(previous.non_opt_in_bindings, key) {key}]
	if len(additions) > 0 {
		let formatted = strings.Join([for key in additions {json.Marshal(key)}], ", ")
		id: "compatibility_metric_added_attributes"
		context: added_attributes: additions
		message:     "Metric '\(name)' cannot change required/recommended attributes (added '{\(formatted)}')"
		level:       "violation"
		signal_type: "metric"
		signal_name: name
	},
]

#PolicyAttributeTypeDisplay: {
	input: #PolicyAttributeType
	text:  string
	if (input & string) != _|_ {text: input & string}
	if input.members != _|_ {text: #"{"members": []}"#}
}

_attributeTypeFindings: [
	if packagePolicy.attribute_type_changes || packagePolicy.attribute_compatibility
	let current = _currentPolicyAttributes
	for key in list.SortStrings([for name, _ in _policyBaselineFacts.attributes {name}])
	let prior = _policyBaselineFacts.attributes[key]
	if prior.stability == "stable"
	if current[key] != _|_
	let after = current[key]
	if json.Marshal(prior.type) != json.Marshal(after.type) {
		let from = (#PolicyAttributeTypeDisplay & {input: prior.type}).text
		let to = (#PolicyAttributeTypeDisplay & {input: after.type}).text
		id:    "compatibility_stable_attribute_changed_type"
		level: "violation"
		context: {
			attribute_key:           key
			previous_attribute_type: prior.type
			attribute_type:          after.type
		}
		if from == "enum" {message: "Attribute '\(key)' was enum, but has new type '\(to)'"}
		if from != "enum" {message: "Attribute '\(key)' was '\(from)', but has new type '\(to)'"}
	},
]

_currentPolicyAttributes: (#ProjectPolicyAttributeFacts & {input: resolvedRegistry.attributes.local}).value
_attributeCompatibilityCandidates: [
	if packagePolicy.attribute_compatibility
	for key in list.SortStrings([for name, _ in _policyBaselineFacts.attributes {name}])
	if _currentPolicyAttributes[key] == _|_ {
		id: "compatibility_removed_attribute"
		context: attribute_key: key
		message: "Attribute '\(key)' no longer exists in the attribute registry"
		level:   "violation"
	},
	if packagePolicy.attribute_compatibility
	for key in list.SortStrings([for name, _ in _policyBaselineFacts.attributes {name}])
	if _currentPolicyAttributes[key] != _|_
	let before = _policyBaselineFacts.attributes[key]
	let after = _currentPolicyAttributes[key]
	if before.stability == "stable" && after.stability != "stable" {
		id: "compatibility_stable_attribute_now_unstable"
		context: attribute_key: key
		message: "Attribute '\(key)' was stable, but has new stability marker"
		level:   "violation"
	},
	if packagePolicy.attribute_compatibility
	for key in list.SortStrings([for name, _ in _policyBaselineFacts.attributes {name}])
	if _currentPolicyAttributes[key] != _|_
	let before = _policyBaselineFacts.attributes[key]
	let after = _currentPolicyAttributes[key]
	if before.type == "enum"
	for member in list.SortStrings([for member, _ in before.members {member}])
	if after.type == "enum" && after.members[member] == _|_ {
		id: "compatibility_stable_enum_member_missing"
		context: {attribute_key: key, member_id: member}
		message: "Enum '\(key)' had member '\(member)', but is no longer defined"
		level:   "violation"
	},
	if packagePolicy.attribute_compatibility
	for key in list.SortStrings([for name, _ in _policyBaselineFacts.attributes {name}])
	if _currentPolicyAttributes[key] != _|_
	let before = _policyBaselineFacts.attributes[key]
	let after = _currentPolicyAttributes[key]
	if before.stability == "stable" && before.type == "enum"
	for member in list.SortStrings([for member, _ in before.members {member}])
	if after.members[member] != _|_
	let prior = before.members[member]
	let current = after.members[member]
	if prior.stability == "stable" && current.stability != "stable" {
		id: "compatibility_stable_enum_member_changed_from_stable"
		context: {attribute_key: key, enum_member_id: member}
		message: "Enum '\(key)' had stable member '\(member)', but is no longer stable"
		level:   "violation"
	},
	if packagePolicy.attribute_compatibility
	for key in list.SortStrings([for name, _ in _policyBaselineFacts.attributes {name}])
	if _currentPolicyAttributes[key] != _|_
	let before = _policyBaselineFacts.attributes[key]
	let after = _currentPolicyAttributes[key]
	if before.stability == "stable" && before.type == "enum"
	for member in list.SortStrings([for member, _ in before.members {member}])
	if after.members[member] != _|_
	let prior = before.members[member]
	let current = after.members[member]
	if prior.value != current.value {
		id: "compatibility_stable_enum_member_changed_from_stable"
		// Stock emits the previous value in both fields; the displayed
		// message still contains the actual new value.
		context: {attribute_key: key, previous_value: prior.value, current_value: prior.value}
		message: "Enum '\(key)' had stable value '\(prior.value)', but is now '\(current.value)'"
		level:   "violation"
	},
]
// Stock's deny set suppresses duplicate findings (identical enum value changes
// under distinct member IDs can produce identical diagnostics).
_attributeCompatibilityUnique: {for finding in _attributeCompatibilityCandidates {
	(json.Marshal(finding)): finding
}}
_attributeCompatibilityFindings: [
	for key in list.SortStrings([for key, _ in _attributeCompatibilityUnique {key}]) {_attributeCompatibilityUnique[key]},
]

// Read only present fields: refinement annotations are produced lazily,
// and chained optional lookups can leave a missing namespace incomplete.
#HasEventRemovalException: {
	input: #ResolvedEvent
	value: len([
		for field, annotations in input if field == "annotations"
		for namespace, fields in annotations if namespace == "compatibility"
		for key, exceptions in fields if key == "policy_exceptions"
		if list.Contains(exceptions, "event_missing") {true},
	]) > 0
}
// The published stock refinement index includes the base event rows too.
_eventRemovalExceptions: [
	for name, event in resolvedRegistry.events
	if (#HasEventRemovalException & {input: event}).value {name},
	for id, refinement in resolvedRegistry.refinements.events
	if (#HasEventRemovalException & {input: refinement.resolved}).value {id},
]
_eventRemovalFindings: [
	if packagePolicy.event_removals
	for name in list.SortStrings([for key, _ in _policyBaselineFacts.events {key}])
	if !list.Contains([for key, _ in resolvedRegistry.events {key}], name)
	if !list.Contains(_eventRemovalExceptions, name)
	if !list.Contains(_eventRemovalExceptions, "event."+name) {
		id: "compatibility_event_missing"
		context: {}
		message:     "Event '\(name)' no longer exists in semantic conventions"
		level:       "violation"
		signal_type: "event"
		signal_name: name
	},
]

_eventStabilityFindings: [
	if packagePolicy.event_stability_changes
	for name in list.SortStrings([for key, _ in _policyBaselineFacts.events {key}])
	if _policyBaselineFacts.events[name].stability == "stable"
	for key, event in resolvedRegistry.events
	if key == name
	if event.stability != "stable" {
		id: "compatibility_event_changed_stability"
		context: {}
		message:     "Event '\(name)' cannot change from stable"
		level:       "violation"
		signal_type: "event"
		signal_name: name
	},
]

_eventBindingRemovalFindings: [
	if packagePolicy.event_binding_removals
	let current = (#ProjectPolicyEventFacts & {input: resolvedRegistry.events}).value
	for name in list.SortStrings([for key, _ in _policyBaselineFacts.events {key}])
	let previous = _policyBaselineFacts.events[name]
	if previous.stability == "stable"
	if current[name] != _|_
	let removed = [for key in previous.binding_keys if !list.Contains(current[name].binding_keys, key) {key}]
	if len(removed) > 0 {
		let formatted = strings.Join([for key in removed {json.Marshal(key)}], ", ")
		id: "compatibility_event_dropped_attributes"
		context: missing_attributes: removed
		message:     "Event '\(name)' cannot remove stable attributes (missing '{\(formatted)}')"
		level:       "violation"
		signal_type: "event"
		signal_name: name
	},
]

// Stock trims ASCII spaces and newlines, not arbitrary whitespace.
_metricBriefPeriodFindings: [
	if packagePolicy.metric_brief_period
	for name in list.SortStrings(_currentMetricNames)
	let trimmed = strings.Trim(resolvedRegistry.metrics[name].brief, " \n")
	if trimmed != ""
	if !strings.HasSuffix(trimmed, ".") {
		id: "naming_convention_metric_brief_period"
		context: brief: trimmed
		message:     "Non-empty metric brief '\(trimmed)' must end with a period (.)."
		level:       "violation"
		signal_type: "metric"
		signal_name: name
	},
]

#MetricNamespaceException: {
	input: #ResolvedMetric
	value: len([
		for field, annotations in input if field == "annotations"
		for namespace, body in annotations if namespace == "naming_conventions"
		for key, entries in body if key == "policy_exceptions"
		if list.Contains(entries, "metric_namespace_collision") {true},
	]) > 0
}
_metricNamespaceCollisionFindings: [
	if packagePolicy.metric_namespace_collisions
	let metrics = resolvedRegistry.metrics
	for descendant in list.SortStrings(_currentMetricNames)
	let child = metrics[descendant]
	if child.deprecated == _|_
	if !(#MetricNamespaceException & {input: child}).value
	let parts = strings.Split(descendant, ".")
	// Check only literal dot-boundary prefixes rather than all metric pairs.
	for i, _ in parts
	if i > 0
	let name = strings.Join(list.Take(parts, i), ".")
	if name != ""
	if metrics[name] != _|_
	let ancestor = metrics[name]
	if ancestor.deprecated == _|_
	if !(#MetricNamespaceException & {input: ancestor}).value {
		id: "naming_convention_metric_namespace_collision"
		context: colliding_metric_name: descendant
		message:     "Metric with name '\(name)' is used as a namespace in the following metric '\(descendant)'."
		level:       "violation"
		signal_type: "metric"
		signal_name: name
	},
]

// Only local registry definitions participate. Dot-boundary prefix enumeration
// preserves nested collisions without making every attribute pair a candidate.
_attributeNamespaceFindings: [
	if packagePolicy.attribute_namespace_collisions
	let local = resolvedRegistry.attributes.local
	for descendant, child in local
	if child.deprecated == _|_
	let parts = strings.Split(descendant, ".")
	for i, _ in parts
	if i > 0
	let name = strings.Join(list.Take(parts, i), ".")
	if local[name] != _|_
	if local[name].deprecated == _|_ {
		id: "naming_convention_attribute_namespace_collision"
		context: {
			attribute_key:           name
			colliding_attribute_key: descendant
		}
		message: "Attribute '\(name)' name is used as a namespace in the following attribute '\(descendant)'."
		level:   "violation"
	},
]

// Generated constant collisions are per signal kind, not global across kinds.
// The canonical snapshot does not admit arbitrary annotations; accepted
// projections with an explicit exclusion do not enter the collision buckets.
#ConstantExcluded: {
	input: {...}
	value: len([
		for k, v in input if k == "annotations"
		for namespace, entries in v if namespace == "code_generation"
		for option, flag in entries if option == "exclude" if flag == true {true},
	]) > 0
}
#ConstantCandidates: {
	input: [string]: {...}
	buckets: {
		for name, signal in input
		if !(#ConstantExcluded & {input: signal}).value {
			(strings.Replace(name, ".", "_", -1)): {(name): true}
		}
	}
}
_signalConstantFindings: [
	if packagePolicy.signal_constant_collisions
	for kind, signals in {
		metric: resolvedRegistry.metrics
		event:  resolvedRegistry.events
		entity: resolvedRegistry.entities
		span:   resolvedRegistry.spans
	}
	let buckets = (#ConstantCandidates & {input: signals}).buckets
	for constant in list.SortStrings([for key, _ in buckets {key}])
	let names = list.SortStrings([for key, _ in buckets[constant] {key}])
	for name in names for other in names if name != other {
		id: "naming_convention_\(kind)_constant_collision"
		context: {colliding_name: other, constant_name: constant}
		message:     "\(kind) '\(name)' has the same constant name '\(constant)' as '\(other)'."
		level:       "violation"
		signal_type: kind
		signal_name: name
	},
]
_attributeConstantFindings: [
	if packagePolicy.attribute_constant_collisions
	let buckets = (#ConstantCandidates & {input: resolvedRegistry.attributes.local}).buckets
	for constant in list.SortStrings([for key, _ in buckets {key}])
	let names = list.SortStrings([for key, _ in buckets[constant] {key}])
	for name in names for other in names if name != other {
		id: "naming_convention_attribute_constant_collision"
		context: {attribute_key: name, colliding_attribute_key: other, constant_name: constant}
		message: "Attribute '\(name)' has the same constant name '\(constant)' as '\(other)'."
		level:   "violation"
	},
]
#EnumCollisionFinding: {
	attribute: string
	member:    string
	text:      string
	finding: {
		id: "naming_convention_enum_member_collision"
		context: {attribute_key: attribute, member_id: member}
		message: text
		level:   "violation"
	}
}
_enumConstantFindings: [
	if packagePolicy.enum_member_collisions
	for name in list.SortStrings([for key, _ in resolvedRegistry.attributes.local {key}])
	let attr = resolvedRegistry.attributes.local[name]
	if (attr.type & #EnumType) != _|_
	let members = {for member in attr.type.members {(member.id): member}}
	let buckets = (#ConstantCandidates & {input: members}).buckets
	for constant in list.SortStrings([for key, _ in buckets {key}])
	let entries = list.SortStrings([for key, _ in buckets[constant] {key}])
	if len(entries) > 1
	for id in entries {
		(#EnumCollisionFinding & {
			attribute: name
			member:    id
			text:      "Member with constant name '\(constant)' (id '\(id)') is defined more than once on attribute '\(name)'. Member constant names must be unique."
		}).finding
	},
]
_enumValueFindings: [
	if packagePolicy.enum_member_collisions
	for name in list.SortStrings([for key, _ in resolvedRegistry.attributes.local {key}])
	let attr = resolvedRegistry.attributes.local[name]
	if (attr.type & #EnumType) != _|_
	let members = [for member in attr.type.members if member.deprecated == _|_ {member}]
	for observed in members
	if len([for other in members if other.value == observed.value {true}]) > 1 {
		(#EnumCollisionFinding & {
			attribute: name
			member:    observed.id
			text:      "Member with value '\(observed.value)' (id '\(observed.id)') is defined more than once on attribute '\(name)'. Member values must be unique."
		}).finding
	},
]
_conventionNamePattern: "^[a-z][a-z0-9]*([._][a-z0-9]+)*$"
_conventionNamespacePattern: "^[a-z0-9_]+\\.([a-z0-9._]+)+$"
_conventionNameHelp: "must consist of lowercase alphanumeric characters separated by '_' and '.'"

_attributeNameFormatFindings: [
	if packagePolicy.name_format
	for name, attr in resolvedRegistry.attributes.local
	if attr.deprecated == _|_ && name !~ _conventionNamespacePattern {
		id: "naming_convention_attr_has_namespace"
		context: {attribute: name}
		message: "Attribute name '\(name)' should have a namespace. Attribute name \(_conventionNameHelp)"
		level: "violation"
	},
]
_enumIDFormatFindings: [
	if packagePolicy.name_format
	for name, attr in resolvedRegistry.attributes.local
	if (attr.type & #EnumType) != _|_
	for member in attr.type.members
	if member.id !~ _conventionNamePattern {
		id: "naming_convention_enum_id"
		context: {attribute: name, member_id: member.id}
		message: "Member id '\(member.id)' on attribute '\(name)' is invalid. Member id \(_conventionNameHelp)"
		level: "violation"
	},
]
_signalNameFormatFindings: [
	if packagePolicy.name_format
	for kind, rule in {
		entity: {subject: "Entity type", suffix: "type", signals: resolvedRegistry.entities}
		span: {subject: "Span type", suffix: "type", signals: resolvedRegistry.spans}
		metric: {subject: "Metric name", suffix: "name", signals: resolvedRegistry.metrics}
		event: {subject: "Event name", suffix: "name", signals: resolvedRegistry.events}
	}
	for name, _ in rule.signals
	if name !~ _conventionNamePattern {
		id: "naming_convention_\(kind)_\(rule.suffix)"
		context: {}
		message: "\(rule.subject) '\(name)' is invalid. \(rule.subject) \(_conventionNameHelp)"
		level: "violation"
		signal_type: kind
		signal_name: name
	},
]

#ComplexAttributeUse: "any" | "template[any]"
#ComplexAttributeFinding: {
	key: string
	type: #ComplexAttributeUse
	usage: string
	group?: string
	kind?: "entity" | "metric"
	signal?: string
	finding: {
		id: "naming_convention_attribute_complex_type_violation"
		context: {
			attribute_key: key
			attribute_type: type
			if group != _|_ {group_id: group}
		}
		message: "Attribute '\(key)' has type '\(type)' and is \(usage). Complex attributes are only allowed on events and spans."
		level: "violation"
		if kind != _|_ {
			signal_type: kind
			signal_name: signal
		}
	}
}
_complexAttributeFindings: [
	if packagePolicy.complex_attribute_usage
	for metric in materialized.metrics for attr in metric.attributes
	if (attr.type & #ComplexAttributeUse) != _|_ {
		(#ComplexAttributeFinding & {
			key: attr.key, type: attr.type, usage: "referenced on metric '\(metric.name)'"
			kind: "metric", signal: metric.name
		}).finding
	},
	if packagePolicy.complex_attribute_usage
	for entity in materialized.entities
	for description, attrs in {"used as identity on entity": entity.identity, "used in description on entity": entity.description}
	for attr in attrs if (attr.type & #ComplexAttributeUse) != _|_ {
		(#ComplexAttributeFinding & {
			key: attr.key, type: attr.type, usage: "\(description) '\(entity.type)'"
			kind: "entity", signal: entity.type
		}).finding
	},
	if packagePolicy.complex_attribute_usage
	for property, groups in materialized if property == "attribute_groups"
	for currentGroup in groups for attr in currentGroup.attributes if (attr.type & #ComplexAttributeUse) != _|_ {
		(#ComplexAttributeFinding & {
			key: attr.key, type: attr.type, usage: "referenced on group '\(currentGroup.id)'"
			group: currentGroup.id
		}).finding
	},
]
// Duplicate enum IDs already fail canonical resolution; no policy can
// manufacture the legacy post-resolution findings for such invalid input.
_namingConventionFindings: list.Concat([
	_attributeNamespaceFindings,
	_signalConstantFindings, _attributeConstantFindings, _enumConstantFindings, _enumValueFindings,
	_attributeNameFormatFindings, _enumIDFormatFindings, _signalNameFormatFindings, _complexAttributeFindings,
	_unboundedAttributeFindings, _referenceAttributeFindings,
])

// Compare effective binding requirements and stability from the CUE snapshot.
_policyStabilityRank: {development: 1, alpha: 2, beta: 3, release_candidate: 4, stable: 5}

#PolicySignalStabilityInput: {
	signal_type: "metric" | "event" | "span" | "entity" | "attribute_group"
	signal_name: string
	stability:   #V2SignalStability
	exceptions: [...string]
	attributes: [...{
		key:                string
		stability:          #V2SignalStability
		requirement_level?: #Requirement
	}]
}

_policySignalStabilityInputs: list.Concat([
	[
		for m in materialized.metrics {
			signal_type: "metric"
			signal_name: m.name
			stability:   m.stability
			exceptions: [for k, a in m if k == "annotations" for n, v in a if n == "stability" for e, entries in v if e == "policy_exceptions" for entry in entries {entry}]
			attributes: [for a in m.attributes {{key: a.key, stability: a.stability, requirement_level: a.requirement_level}}]
		},
	],
	[
		for event in materialized.events {
			signal_type: "event"
			signal_name: event.name
			stability:   event.stability
			exceptions: [for k, a in event if k == "annotations" for n, v in a if n == "stability" for e, entries in v if e == "policy_exceptions" for entry in entries {entry}]
			attributes: [for a in event.attributes {{key: a.key, stability: a.stability, requirement_level: a.requirement_level}}]
		},
	],
	[
		for span in materialized.spans {
			signal_type: "span"
			signal_name: span.type
			stability:   span.stability
			exceptions: [for k, a in span if k == "annotations" for n, v in a if n == "stability" for e, entries in v if e == "policy_exceptions" for entry in entries {entry}]
			attributes: [for a in span.attributes {{key: a.key, stability: a.stability, requirement_level: a.requirement_level}}]
		},
	],
	[
		for _, group in _publicAttributeGroups {
			signal_type: "attribute_group"
			signal_name: group.id
			stability:   group.stability
			exceptions: []
			attributes: [for attrKey, a in group.attributes {{key: attrKey, stability: a.stability, requirement_level: a.requirement_level}}]
		},
	],
	[
		for entity in materialized.entities {
			signal_type: "entity"
			signal_name: entity.type
			stability:   entity.stability
			exceptions: [for k, a in entity if k == "annotations" for n, v in a if n == "stability" for e, entries in v if e == "policy_exceptions" for entry in entries {entry}]
			attributes: list.Concat([
				[for a in entity.identity {{key: a.key, stability: a.stability}}],
				[for a in entity.description {{key: a.key, stability: a.stability, requirement_level: a.requirement_level}}],
			])
		},
	],
]) & [...#PolicySignalStabilityInput]

_signalBindingStabilityFindings: [
	if packagePolicy.signal_binding_stability
	for signal in _policySignalStabilityInputs
	let exception = "\(signal.signal_type)_lower_stability_attribute"
	if !list.Contains(signal.exceptions, exception)
	for attr in signal.attributes
	if len([for k, v in attr if k == "requirement_level" if (v & #OptInRequirement) != _|_ {true}]) == 0
	if _policyStabilityRank[signal.stability] > _policyStabilityRank[attr.stability] {
		id: "stability_\(exception)"
		context: {attribute_key: attr.key, attribute_stability: attr.stability, signal_stability: signal.stability}
		message:     "\(signal.signal_type) '\(signal.signal_name)' has stability '\(signal.stability)' which is higher than the stability '\(attr.stability)' of attribute '\(attr.key)'; lower-stability attributes are only allowed at 'opt_in' requirement level"
		level:       "violation"
		signal_type: signal.signal_type
		signal_name: signal.signal_name
	},
]

_enumMemberStabilityFindings: [
	if packagePolicy.enum_member_stability
	for key, attr in resolvedRegistry.attributes.local
	if attr.type.members != _|_
	for member in attr.type.members
	if _policyStabilityRank[member.stability] > _policyStabilityRank[attr.stability] {
		id: "stability_enum_member_higher_than_attribute"
		context: {attribute_key: key, attribute_stability: attr.stability, member_id: member.id, member_stability: member.stability}
		message: "Member '\(member.id)' of the attribute '\(key)' has stability '\(member.stability)' which is higher than the attribute stability '\(attr.stability)'"
		level:   "violation"
	},
]

// Removed entity exceptions are read from effective current entity refinements,
// not baseline metadata or other signal kinds. Match the published refinement
// ID or its legacy entity-prefix variant, as the pinned stock rule does.
_policyEntityRefinements: json.Unmarshal(json.Marshal({
	for field, refinements in resolvedRegistry.refinements if field == "entities" {refinements}
}))
_entityRemovalExceptions: [
	for id, refinement in _policyEntityRefinements
	if refinement.resolved.annotations.compatibility.policy_exceptions != _|_
	if list.Contains(refinement.resolved.annotations.compatibility.policy_exceptions, "entity_missing") {id},
]
_entityCompatibilityFindings: [
	if packagePolicy.entity_compatibility
	let current = (#ProjectPolicyEntityFacts & {input: resolvedRegistry.entities}).value
	for name in list.SortStrings([for key, _ in _policyBaselineFacts.entities {key}])
	if current[name] == _|_
	if !list.Contains(_entityRemovalExceptions, name)
	if !list.Contains(_entityRemovalExceptions, "entity."+name) {
		id: "compatibility_entity_missing"
		context: {}
		message: "Entity '\(name)' no longer exists in semantic conventions"
		level: "violation"
		signal_type: "entity"
		signal_name: name
	},
	if packagePolicy.entity_compatibility
	let current = (#ProjectPolicyEntityFacts & {input: resolvedRegistry.entities}).value
	for name in list.SortStrings([for key, _ in _policyBaselineFacts.entities {key}])
	let previous = _policyBaselineFacts.entities[name]
	if previous.stability == "stable" && current[name] != _|_
	for section in ["identity", "description"]
	let field = section + "_keys"
	let missing = [for key in previous[field] if !list.Contains(current[name][field], key) {key}]
	if len(missing) > 0 {
		let formatted = strings.Join([for key in missing {json.Marshal(key)}], ", ")
		id: "compatibility_entity_missing_attribute"
		context: (section+"_missing_attributes"): missing
		message: "Entity '\(name)' cannot remove attributes from \(section) (missing '{\(formatted)}')"
		level: "violation"
		signal_type: "entity"
		signal_name: name
	},
	if packagePolicy.entity_compatibility
	let current = (#ProjectPolicyEntityFacts & {input: resolvedRegistry.entities}).value
	for name in list.SortStrings([for key, _ in _policyBaselineFacts.entities {key}])
	let previous = _policyBaselineFacts.entities[name]
	if previous.stability == "stable" && current[name] != _|_
	let added = [for key in current[name].identity_keys if !list.Contains(previous.identity_keys, key) {key}]
	if len(added) > 0 {
		let formatted = strings.Join([for key in added {json.Marshal(key)}], ", ")
		id: "compatibility_entity_changed_identity"
		context: added_attributes: added
		message: "Entity '\(name)' cannot change identity. (Found new attributes '{\(formatted)}')"
		level: "violation"
		signal_type: "entity"
		signal_name: name
	},
]

_attributeGroupCompatibilityFindings: [
	if packagePolicy.attribute_group_compatibility
	let current = (#ProjectPolicyAttributeGroupFacts & {input: resolvedRegistry}).value
	for name in list.SortStrings([for key, _ in _policyBaselineFacts.attribute_groups {key}])
	for finding in (#PolicyAttributeGroupChange & {
			id: name
			before: _policyBaselineFacts.attribute_groups[name]
			after: [for id, group in current if id == name {group}]
		}).findings {finding},
]
#PolicyAttributeGroupChange: {
	id: string
	let groupID = id
	before: #PolicyAttributeGroupFact
	after: [] | [#PolicyAttributeGroupFact]
	findings: [
		if len(after) == 0 {
			id: "compatibility_attribute_group_removed"
			context: attribute_group_id: groupID
			message: "Attribute group '\(groupID)' no longer exists in semantic conventions"
		},
		if len(after) == 1 && before.stability == "stable"
		if after[0].stability != "stable" {
			id: "compatibility_attribute_group_changed_stability"
			context: attribute_group_id: groupID
			message: "Attribute group '\(groupID)' cannot change from stable"
		},
		if len(after) == 1 && before.stability == "stable"
		let missing = [for key in before.binding_keys if !list.Contains(after[0].binding_keys, key) {key}]
		if len(missing) != 0 {
			let formatted = strings.Join([for key in missing {json.Marshal(key)}], ", ")
			id: "compatibility_attribute_group_dropped_attributes"
			context: {attribute_group_id: groupID, missing_attributes: missing}
			message: "Attribute group '\(groupID)' cannot remove attributes (missing '{\(formatted)}')"
		},
		if len(after) == 1 && before.stability == "stable"
		let added = [for key in after[0].non_opt_in_bindings if !list.Contains(before.non_opt_in_bindings, key) {key}]
		if len(added) != 0 {
			let formatted = strings.Join([for key in added {json.Marshal(key)}], ", ")
			id: "compatibility_attribute_group_added_attributes"
			context: {attribute_group_id: groupID, added_attributes: added}
			message: "Attribute group '\(groupID)' cannot add required/recommended attributes (added '{\(formatted)}')"
		},
	] & [...{level: "violation", signal_type: "attribute_group", signal_name: groupID}]
}

// Attribute rename targets are local definitions, not imported bindings.
// Compare the first resolved enum member, as the pinned after-resolution rule
// does. Keep numeric values exact; only their JSON category matters here.
#DeprecationRenameFinding: {
	id: "deprecation_attribute_renamed_to_type_mismatch"
	level: "violation"
	context: {attribute_key: string, renamed_to: string, old_type?: string, new_type?: string}
	message: string
}

_deprecatedLocalAttributes: [
	for oldKey, attr in resolvedRegistry.attributes.local
	if attr.deprecated != _|_ if attr.deprecated.reason == "renamed" {
		key: oldKey
		source: attr
		target_key: attr.deprecated.renamed_to
		destination: [for newKey, target in resolvedRegistry.attributes.local if newKey == attr.deprecated.renamed_to {target}]
	},
]
_localMetricDeprecationRenameFindings: [
	// The resolver checks existence and kind. The stock policy separately
	// rejects an existing retired metric as a replacement. Limit this
	// projection to base metrics authored in the same local registry.
	if packagePolicy.deprecation_renames
	for key, _ in registry.metrics
	let metric = resolvedRegistry.metrics[key]
	if metric.deprecated != _|_ if metric.deprecated.reason == "renamed"
	let target = metric.deprecated.renamed_to
	if registry.metrics[target] != _|_
	if resolvedRegistry.metrics[target].deprecated != _|_ {
		id: "deprecation_metric_renamed_to_invalid"
		message: "Metric '\(key)' was renamed to '\(target)', but the new metric does not exist or is deprecated."
		level: "violation"
		context: renamed_to: target
		signal_type: "metric"
		signal_name: key
	},
]
_legacyDeprecationRenameFindings: [
	if packagePolicy.deprecation_renames
	for row in _deprecatedLocalAttributes
	if len(row.destination) == 0 || row.destination[0].deprecated != _|_ {
		id: "deprecation_attribute_renamed_to_invalid"
		message: "Attribute '\(row.key)' was renamed to '\(row.target_key)', but the new attribute does not exist or is deprecated."
		level: "violation"
		context: {attribute_key: row.key, renamed_to: row.target_key}
	},
	if packagePolicy.deprecation_renames
	for row in _deprecatedLocalAttributes if len(row.destination) == 1
	let original = row.source.type
	let replacement = row.destination[0].type
	for finding in [
		if (original & string) != _|_ && (replacement & string) != _|_
		if original != replacement {
			message: "Attribute '\(row.key)' was renamed to '\(row.target_key)', but the new attribute type '\(replacement)' is not the same as the old attribute type '\(original)'."
			context: {old_type: original, new_type: replacement}
		},
		if original == "string" && replacement.members != _|_
		if (replacement.members[0].value & string) == _|_ {
			message: "String attribute '\(row.key)' was renamed to enum attribute '\(row.target_key)', but the new attribute member type is not a string type"
		},
		if original == "int" && replacement.members != _|_
		if (replacement.members[0].value & number) == _|_ {
			message: "Int attribute '\(row.key)' was renamed to enum attribute '\(row.target_key)', but the new attribute member type is not a number"
		},
		if original.members != _|_ && replacement.members != _|_
		if len(original.members) > 0 && len(replacement.members) > 0
		let old = original.members[0].value
		let new = replacement.members[0].value
		if !(((old & string) != _|_ && (new & string) != _|_) ||
			((old & number) != _|_ && (new & number) != _|_) ||
			((old & bool) != _|_ && (new & bool) != _|_)) {
			message: "Enum attribute '\(row.key)' was renamed to '\(row.target_key)', but the value types are not the same."
		},
		if original.members != _|_ && (replacement & string) != _|_
		if (original.members[0].value & string) != _|_ && replacement != "string" {
			message: "Enum attribute '\(row.key)' with string values was renamed to '\(row.target_key)', but the new attribute type is '\(replacement)'."
		},
		if original.members != _|_ && (replacement & string) != _|_
		if (original.members[0].value & number) != _|_ && replacement != "int" {
			message: "Enum attribute '\(row.key)' with int values was renamed to '\(row.target_key)', but the new attribute type is '\(replacement)'."
		},
	] {
		#DeprecationRenameFinding
		finding
		context: {attribute_key: row.key, renamed_to: row.target_key}
	},
	if packagePolicy.deprecation_renames
	for key, attr in resolvedRegistry.attributes.local
	if attr.type.members != _|_
	for member in attr.type.members
	if member.deprecated != _|_ if member.deprecated.reason == "renamed"
	let target = member.deprecated.renamed_to
	if len([for item in attr.type.members if item.id == target if item.deprecated == _|_ {true}]) == 0 {
		id: "deprecation_enum_member_renamed_to_invalid"
		message: "Member '\(member.id)' of the attribute '\(key)' was renamed to '\(target)', but the new member does not exist or is deprecated."
		level: "violation"
		context: {attribute_key: key, member_id: member.id, renamed_to: target}
	},
]

// Regorus set order compares context maps first. This closed rule family
// emits string-valued contexts only; compare sorted key/value pairs, then
// the deterministic id and message. Preserve the existing attribute/enum
// report order when the new local metric rule contributes nothing.
let mixedDeprecationFindings = list.Concat([
	_legacyDeprecationRenameFindings,
	_localMetricDeprecationRenameFindings,
])
#DeprecationOrderKey: {
	index: int
	context: [...string]
	id: string
	message: string
}
let deprecationOrderKeys = [for i, f in mixedDeprecationFindings {
	#DeprecationOrderKey
	index: i
	context: list.Concat([for key in list.SortStrings([for k, _ in f.context {k}]) {
		[key, f.context[key] & string]
	}])
	id: f.id
	message: f.message
}]
_deprecationRenameFindings: {
	if len(_localMetricDeprecationRenameFindings) == 0 {
		_legacyDeprecationRenameFindings
	}
	if len(_localMetricDeprecationRenameFindings) > 0 {
		let order = list.Sort(deprecationOrderKeys, {
			x: #DeprecationOrderKey
			y: #DeprecationOrderKey
			let differences = [for i, value in x.context if i < len(y.context)
				if value != y.context[i] {value < y.context[i]}]
			if len(differences) > 0 {less: differences[0]}
			if len(differences) == 0 {
				less: len(x.context) < len(y.context) ||
					(len(x.context) == len(y.context) && (x.id < y.id ||
						(x.id == y.id && x.message < y.message)))
			}
		})
		[for key in order {mixedDeprecationFindings[key.index]}]
	}
}

_declarativePolicyProviderChecks: [
	for _, rule in packagePolicy.rules if rule.select.kind == "stable_metric_external_entity" {
		let owner = rule.select.owner
		if !list.Contains(resolvedRegistry.dependencies.direct, owner) || resolvedRegistry.external_entities[owner] == _|_ {
			error("entity stability policy requires an exact direct provider owner: \(owner)")
		}
	},
]
_declarativePolicyFindings: [
	for ruleID in list.SortStrings([for id, _ in packagePolicy.rules {id}])
	let rule = packagePolicy.rules[ruleID]
	for row in (#EvaluateDeclarativePostResolutionRule & {id: ruleID, policy: rule}).findings {row},
]
// Match selected external leaves by the witnessed owner and canonical
// entity type. The map deduplicates repeated appearances in an association
// tree without coalescing different owners or falling back to a local name.
#PolicyAssociationLeaves: {
	input: #ResolvedAssociation
	leaves: list.Concat([
		[for key, _ in input if key == "type" {input}],
		for key, children in input if key == "all_of" || key == "one_of" {
			list.Concat([for child in children {(#PolicyAssociationLeaves & {input: child}).leaves}])
		},
	])
}
#PolicySelectedExternalEntityStability: {
	owner: #SchemaURL
	metric: #ResolvedMetric
	let facts = resolvedRegistry.external_entities[owner]
	let targets = {
		for field, tree in metric if field == "entity_associations"
		for entry in tree
		for leaf in (#PolicyAssociationLeaves & {input: entry}).leaves
		for k, origin in leaf if k == "provenance"
		if origin.source == owner {
			(leaf.type): true
		}
	}
	observed: [
		for id in list.SortStrings([for key, _ in targets {key}]) {
			type: id
			let evidence = facts[id].stability_evidence
			if evidence == _|_ {error("missing observed stability for \(owner)#\(id)")}
			if evidence != _|_ {
				value: evidence.value
				_ownerMatch: true & (evidence.provenance.source == owner)
			}
		},
	]
}
#EvaluateDeclarativePostResolutionRule: {
	id:     #PolicyRuleID
	policy: #DeclarativePostResolutionRule
	let ruleID = id
	let selector = policy.select
	let disposition = policy.diagnostic
	findings: [
		if selector.kind == "schema_publication"
		if selector.schema_url == resolvedRegistry.publication.schema_url {
			id:      ruleID
			level:   disposition.level
			message: disposition.message
		},
		if selector.kind == "stable_metric_external_entity"
		for name in list.SortStrings([for id, _ in resolvedRegistry.metrics {id}])
		let sourceMetric = resolvedRegistry.metrics[name]
		if sourceMetric.stability == "stable" && sourceMetric.provenance == _|_
		for target in (#PolicySelectedExternalEntityStability & {owner: selector.owner, metric: sourceMetric}).observed
		if target.value != "stable" {
			id:          ruleID
			level:       disposition.level
			signal_name: name
			message:     "\(disposition.message) '\(name)' is associated with entity '\(target.type)', which is '\(target.value)'"
			context: {entity_type: target.type, entity_stability: target.value}
		},
		if selector.kind == "span_sampling"
		for name, span in resolvedRegistry.spans
		if name == selector.span_type
		for scope, symbols in resolvedRegistry.dependency_symbols if scope == "spans"
		for symbolID, symbol in symbols if symbolID == name
		if symbol.selected_owner == selector.owner
		let key = selector.attribute
		let bound = span.attributes[key]
		if bound != _|_
		let state = (#PolicySpanSamplingFact & {binding: bound}).state
		if state == selector.state {
			id:          ruleID
			level:       disposition.level
			message:     disposition.message
			signal_type: "span"
			signal_name: name
			context: {attr: key, owner: selector.owner, sampling_state: state}
		},
		if selector.kind == "metric_binding"
		for name in list.SortStrings([for id, _ in resolvedRegistry.metrics {id}])
		if len([for field, requested in selector if field == "metric_name" if requested != name {true}]) == 0
		let metric = resolvedRegistry.metrics[name]
		if len([for field, requested in selector if field == "instrument" if requested != metric.instrument {true}]) == 0
		for key, binding in metric.attributes
		if key == selector.attribute && binding.requirement_level == selector.requirement {
			id:          ruleID
			level:       disposition.level
			message:     disposition.message
			signal_type: "metric"
			signal_name: name
			context: attr: key
		},
	]
}

packageFindings: {
	if _policyNameGlobReady && _policyNameGlobBound && _policy_requires_CUE_baseline {
		list.Concat([_namingConventionFindings, [
			for f in _rawPackageFindings
			if len([
				for index, exception in packagePolicy.exclude
				if exception.id == f.id
				if exception.signal_type == f.signal_type
				let matchedName = [
					if exception.signal_name != _|_
					if exception.signal_name == f.signal_name {true},
					if exception.signal_names != _|_
					if list.Contains(_policyNameGlobProof["\(index)"].names, f.signal_name) {true},
				]
				if len(matchedName) != 0
				let matches = [
					if exception.context == _|_ {true},
					if exception.context != _|_
					if exception.context.attr == f.context.attr {true},
				]
				if len(matches) != 0 {true}
			]) == 0 {f},
		], _spanRemovalFindings, _spanRetainedCompatibilityFindings, _metricShapeFindings, _metricBindingAdditionFindings, _legacyStableMetricBindingFindings, _attributeTypeFindings, _attributeCompatibilityFindings, _eventBindingRemovalFindings, _eventRemovalFindings, _eventStabilityFindings, _metricRemovalFindings, _metricStabilityFindings, _metricBriefPeriodFindings, _metricNamespaceCollisionFindings, _signalBindingStabilityFindings, _enumMemberStabilityFindings, _deprecationRenameFindings, _entityCompatibilityFindings, _attributeGroupCompatibilityFindings, _declarativePolicyFindings])
	}
}

// A missing value-size annotation and authored false both permit ordinary
// use, but remain distinct in the canonical attribute and catalog.
#UnboundedAttributeUse: {
	attr: {...}
	value: len([
		for field, annotation in attr if field == "annotations"
		for namespace, settings in annotation if namespace == "value"
		for key, flag in settings if key == "unbounded_size" && flag {true},
	]) == 1
}
_unboundedRequiredSignals: list.Concat([
	[for span in materialized.spans {{kind: "span", name: span.type, attributes: span.attributes}}],
	[for event in materialized.events {{kind: "event", name: event.name, attributes: event.attributes}}],
	[for entity in materialized.entities {{kind: "entity", name: entity.type, attributes: entity.description}}],
])
_unboundedAttributeFindings: [
	if packagePolicy.unbounded_attributes
	for signal in _unboundedRequiredSignals
	for a in signal.attributes
	if a.requirement_level == "required" && (#UnboundedAttributeUse & {attr: a}).value {
		id: "unbounded_attribute_required"
		message: "Attribute '\(a.key)' on \(signal.kind) '\(signal.name)' is marked as unbounded and cannot be required."
		level: "violation"
		context: attribute_key: a.key
		signal_type: signal.kind
		signal_name: signal.name
	},
	if packagePolicy.unbounded_attributes
	for field, groups in materialized if field == "attribute_groups"
	for group in groups
	for a in group.attributes
	if a.requirement_level == "required" && (#UnboundedAttributeUse & {attr: a}).value {
		id: "unbounded_attribute_required"
		message: "Attribute '\(a.key)' on group '\(group.id)' is marked as unbounded and cannot be required."
		level: "violation"
		context: {attribute_key: a.key, group_id: group.id}
	},
	if packagePolicy.unbounded_attributes
	for metric in materialized.metrics for a in metric.attributes
	if (#UnboundedAttributeUse & {attr: a}).value {
		id: "unbounded_attribute_metric"
		message: "Attribute '\(a.key)' is marked as unbounded and cannot be used on metric '\(metric.name)'."
		level: "violation"
		context: attribute_key: a.key
		signal_type: "metric"
		signal_name: metric.name
	},
	if packagePolicy.unbounded_attributes
	for entity in materialized.entities for a in entity.identity
	if (#UnboundedAttributeUse & {attr: a}).value {
		id: "unbounded_attribute_entity_identity"
		message: "Attribute '\(a.key)' is marked as unbounded and cannot be used as identity on entity '\(entity.type)'."
		level: "violation"
		context: attribute_key: a.key
		signal_type: "entity"
		signal_name: entity.type
	},
]

// Stock's registry list is scoped to this registry, not its dependency catalog.
// The use-site check below uses effective bindings, including inherited ones.
#ReferenceTypeDisplay: {
	value: string
	text:  value
} | {
	value: #EnumType
	_members: [
		for member in value.members
		let leaf = {
			_fields: [
				for key, field in member if key != "deprecated" && key != "annotations" {
					"\(json.Marshal(key)): \(json.Marshal(field))"
				},
				for key, annotations in member if key == "annotations"
				let namespaces = [
					for name, tag in annotations if name == "privacy_sensitivity" {
						"\(json.Marshal(name)): \(json.Marshal(tag))"
					},
					for name, namespace in annotations if name != "privacy_sensitivity"
					let flags = [for flag, setting in namespace {"\(json.Marshal(flag)): \(json.Marshal(setting))"}] {
						"\(json.Marshal(name)): {\(strings.Join(flags, ", "))}"
					},
				] {
					"\(json.Marshal(key)): {\(strings.Join(list.SortStrings(namespaces), ", "))}"
				},
				for key, deprecated in member if key == "deprecated"
				let rendered = list.SortStrings([for name, field in deprecated {
					"\(json.Marshal(name)): \(json.Marshal(field))"
				}]) {
					"\"deprecated\": {\(strings.Join(rendered, ", "))}"
				},
			]
			// The stock object printer sorts property names, including deprecated.
			text: "{\(strings.Join(list.SortStrings(_fields), ", "))}"
		} {leaf.text},
	]
	text: "{\"members\": [\(strings.Join(_members, ", "))]}"
}

_policyReferenceDefinitions: [
	if packagePolicy.reference_attributes
	for key, definition in resolvedRegistry.attributes.local
	if strings.HasSuffix(key, "_ref") {
		name: key
		base: strings.TrimSuffix(key, "_ref")
		ref:  definition
	},
]
_policyReferenceSignalSources: {
	span: {base: resolvedRegistry.spans, refinements: resolvedRegistry.refinements.spans}
	event: {base: resolvedRegistry.events, refinements: resolvedRegistry.refinements.events}
	entity: {
		base: resolvedRegistry.entities
		refinements: {
			for field, values in resolvedRegistry.refinements if field == "entities" {values}
		}
	}
}
#ReferenceSignal: {
	kind: "span" | "event" | "entity"
	name: string
	keys: [...string]
}
_policyReferenceSignals: [
	if packagePolicy.reference_attributes
	for signalKind, sources in _policyReferenceSignalSources
	for signalName, signal in sources.base if signal.deprecated == _|_ {
		#ReferenceSignal
		kind: signalKind
		name: signalName
		if signalKind == "entity" {keys: [for key, _ in signal.description {key}]}
		if signalKind != "entity" {keys: [for key, _ in signal.attributes {key}]}
	},
	if packagePolicy.reference_attributes
	for signalKind, sources in _policyReferenceSignalSources
	for signalName, refinement in sources.refinements
	if sources.base[signalName] == _|_ && refinement.resolved.deprecated == _|_ {
		#ReferenceSignal
		kind: signalKind
		name: signalName
		if signalKind == "entity" {keys: [for key, _ in refinement.resolved.description {key}]}
		if signalKind != "entity" {keys: [for key, _ in refinement.resolved.attributes {key}]}
	},
]
_referenceAttributeFindings: [
	for row in _policyReferenceDefinitions
	if resolvedRegistry.attributes.local[row.base] == _|_ {
		id:      "naming_convention_attribute_ref_counterpart_missing"
		message: "Attribute '\(row.name)' ends with '_ref' but counterpart attribute '\(row.base)' does not exist."
		level:   "violation"
		context: {attribute_key: row.name, base_key: row.base}
	},
	for row in _policyReferenceDefinitions
	if row.ref.type != "string" {
		id: "naming_convention_attribute_ref_type_violation"
		let display = (#ReferenceTypeDisplay & {value: row.ref.type}).text
		message: "Attribute '\(row.name)' ends with '_ref' and must have type 'string', but got '\(display)'."
		level:   "violation"
		context: {attribute_key: row.name, attribute_type: row.ref.type}
	},
	for row in _policyReferenceDefinitions
	if row.ref.deprecated == _|_
	let base = resolvedRegistry.attributes.local[row.base]
	if base != _|_
	if len([for key, annotations in base if key == "annotations"
		for key, item in annotations if key == "value"
		for key, flag in item if key == "unbounded_size" if flag == true {true},
	]) == 0 {
		id:      "naming_convention_attribute_ref_counterpart_not_unbounded"
		message: "Attribute '\(row.name)' ends with '_ref' and requires counterpart attribute '\(row.base)' to set annotations.value.unbounded_size: true."
		level:   "violation"
		context: {attribute_key: row.name, base_key: row.base}
	},
	for signal in _policyReferenceSignals
	for name in signal.keys
	if strings.HasSuffix(name, "_ref")
	let base = strings.TrimSuffix(name, "_ref")
	if !list.Contains(signal.keys, base) {
		id:      "naming_convention_signal_ref_missing_base"
		message: "\(signal.kind) '\(signal.name)' includes reference attribute '\(name)' and must also include '\(base)'."
		level:   "violation"
		context: {attribute_key: name, base_key: base}
		signal_type: signal.kind
		signal_name: signal.name
	},
]
