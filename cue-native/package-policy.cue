// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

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

packagePolicy: close({
	forbidden_required_metric_attributes: {[string]: true}
	span_removals: *false | bool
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
baselineSpanTypes?: [...string] & list.UniqueItems()
_hasAttributeRestrictions:                              len(packagePolicy.forbidden_required_metric_attributes) > 0
_forbidden_required_metric_attributes_or_span_removals: true & (_hasAttributeRestrictions || packagePolicy.span_removals)
_span_removals_requires_CUE_baseline:                   packagePolicy.span_removals & (baselineSpanTypes != _|_)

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
	for span in baselineSpanTypes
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

packageFindings: {
	if _policyNameGlobReady && _policyNameGlobBound {
		list.Concat([[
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
		], _spanRemovalFindings])
	}
}
