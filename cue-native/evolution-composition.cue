// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

// These are concrete plans already validated, separately, by evolution.cue.
// Constrain the join without re-running edge admission or widening payloads.
_first: close({
	mapping_version: "weaver.cue/evolution/1"
	mode:            "conditionally_reversible"
	from:            #SchemaURL
	to:              #SchemaURL & !=from
	mapped_metrics:  1
	integer_gauge_widening: close({metric: string & !="", from_type: "int32", to_type: "int64"})
	inverse_scope: "only_values_in_int32_range"
	inverse_domain: close({minimum: -2147483648, maximum: 2147483647})
	deployment_rollback_proven: false
	rollout: close({reason: string & !="", checkpoint: string & !=""})
})
_next: close({
	mapping_version: "weaver.cue/evolution/1"
	mode:            "reversible"
	from:            _first.to
	to:              #SchemaURL & !=from & !=_first.from
	mapped_metrics:  1
	forward: {[string]: string & !=""}
	reverse: {[string]: string & !=""}
})
_joinedRenameSource: _first.integer_gauge_widening.metric
_joinedRenameTarget: _next.forward[_joinedRenameSource]
compositionAdmitted: true & (
	list.SortStrings([for key, _ in _next.forward {key}]) == [_joinedRenameSource] &&
	list.SortStrings([for key, _ in _next.reverse {key}]) == [_joinedRenameTarget] &&
	_next.reverse[_joinedRenameTarget] == _joinedRenameSource)
