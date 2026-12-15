@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

// Both inputs are plans exported separately by evolution.cue against the
// same concrete intermediate snapshot. Constrain only their supported joins.
#CompositionBasePlan: {
	mapping_version: "weaver.cue/evolution/1"
	from:            #SchemaURL
	to:              #SchemaURL & !=from
	mapped_metrics:  1
	...
}
#RenamePlan: #CompositionBasePlan & ({
	mode:       "reversible"
	operation?: _|_ // Span operation is not a metric rename.
	forward:    {[string]: string & !=""}
	reverse:    {[string]: string & !=""}
})
#GaugeWidthPlan: #CompositionBasePlan & {
	mode:                       "conditionally_reversible"
	integer_gauge_widening:     close({metric: string & !="", from_type: "int32", to_type: "int64"})
	inverse_scope:              "only_values_in_int32_range"
	inverse_domain:             close({minimum: -2147483648, maximum: 2147483647})
	deployment_rollback_proven: false
	rollout:                    close({reason: string & !="", checkpoint: string & !=""})
}
#CoarseningPlan: #CompositionBasePlan & {
	mode:                 "rollout_only"
	histogram_coarsening: close({metric: string & !="", from_bounds: [...number], to_bounds: [...number]})
	rollout:              close({reason: string & !="", checkpoint: string & !=""})
}
_first: #GaugeWidthPlan | #RenamePlan
_next: (#RenamePlan | #CoarseningPlan) & {
	from: _first.to
	to:   !=_first.from
}

compositionMode: "conditionally_reversible" | "rollout_only" | "reversible"
_supported: true & (
	(_first.mode == "conditionally_reversible" && _next.mode == "reversible") ||
		(_first.mode == "reversible" && (_next.mode == "rollout_only" || _next.mode == "reversible")))
if _first.mode == "reversible" && _next.mode == "reversible" {
	let first = [for key, value in _first.forward {{source: key, target: value}}]
	let firstInverse = [for key, value in _first.reverse {{source: value, target: key}}]
	let next = [for key, value in _next.forward {{source: key, target: value}}]
	let nextInverse = [for key, value in _next.reverse {{source: value, target: key}}]
	compositionMode: "reversible"
	_joined: true & (
		len(first) == 1 && len(next) == 1 &&
			first == firstInverse && next == nextInverse &&
			first[0].target == next[0].source &&
			list.UniqueItems([first[0].source, first[0].target, next[0].target]))
}
if _first.mode == "conditionally_reversible" && _next.mode == "reversible" {
	let gaugeName = _first.integer_gauge_widening.metric
	let forwardEndpoints = [for key, value in _next.forward {{source: key, target: value}}]
	let reverseEndpoints = [for key, value in _next.reverse {{source: value, target: key}}]
	compositionMode: "conditionally_reversible"
	_joined: true & (
		list.SortStrings([for edge in forwardEndpoints {
			edge.source...
		}]) == [gaugeName] &&
			forwardEndpoints == reverseEndpoints)
}
if _first.mode == "reversible" && _next.mode == "rollout_only" {
	let histogramName = _next.histogram_coarsening.metric
	let forwardEndpoints = [for key, value in _first.forward {{source: key, target: value}}]
	let reverseEndpoints = [for key, value in _first.reverse {{source: value, target: key}}]
	compositionMode: "rollout_only"
	_joined: true & (
		list.SortStrings([for edge in forwardEndpoints {
			edge.target...
		}]) == [histogramName] &&
			forwardEndpoints == reverseEndpoints)
}
_joined: true
