@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package stats

import (
	"list"
	"strconv"
	"strings"
)

#Counts: [string]: int & >=0
#Common: {
	count:               int & >=0
	deprecated_count:    int & >=0
	total_with_note:     int & >=0
	stability_breakdown: #Counts
}

// Check raw presence separately from the typed rendering shape. In particular,
// omitted map inputs must not be synthesized as empty maps by their constraints.
context: _
_checked: context & {
	version: "v2"
	registry: {
		attributes: {
			attribute_count:          int & >=0
			deprecated_count:         int & >=0
			attribute_type_breakdown: #Counts
			stability_breakdown:      #Counts
		}
		entities: {
			common:                              #Common
			entity_identity_length_distribution: #Counts
			...
		}
		events:  {common: #Common, ...}
		metrics: {common: #Common, instrument_breakdown: #Counts, unit_breakdown: #Counts, ...}
		spans:   {common: #Common, span_kind_breakdown: #Counts, ...}
		...
	}
	...
}

#CountLines: {
	counts:     #Counts
	byCount:    bool
	capitalize: *false | bool
	let keys = list.SortStrings([for k, _ in counts {
		k...
	}])
	order: [...string]
	if byCount {
		order: list.Sort(keys, {x: string, y: string, less: counts[x] > counts[y] || (counts[x] == counts[y] && x < y)})
	}
	if !byCount {
		order: list.Sort(keys, {x: string, y: string, less: strings.ToLower(x) < strings.ToLower(y) ||
			(strings.ToLower(x) == strings.ToLower(y) && x < y)
		})
	}
	value: strings.Join([for k in order {
		let label = {
			if !capitalize {
				out: k...
			}
			if capitalize {out: strings.ToUpper(strings.SliceRunes(k, 0, 1)) + strings.SliceRunes(k, 1, len(k))}
		}
		"    - \(label.out): \(counts[k])\n"
	}], "")
}

_attr:    _checked.registry.attributes
_entity:  _checked.registry.entities
_events:  _checked.registry.events
_metrics: _checked.registry.metrics
_spans:   _checked.registry.spans

#SignalText: {
	stats: #Common
	value: """
		  - count: \(stats.count)
		  - deprecated: \(stats.deprecated_count)
		  - stability breakdown:
		\((#CountLines & {counts: stats.stability_breakdown, byCount: false}).value)  - total with note: \(stats.total_with_note)
		"""
}

_sizes:         list.Sort([for key, _ in _entity.entity_identity_length_distribution {strconv.Atoi(key)}], list.Ascending)
_entityLengths: strings.Join([for size in _sizes {"      - \(size): \(_entity.entity_identity_length_distribution["\(size)"])\n"}], "")

// Each term must be present before the output can be selected.
_checkedMaps: (
	len(context.registry.attributes.attribute_type_breakdown) +
		len(context.registry.attributes.stability_breakdown) +
		len(context.registry.entities.entity_identity_length_distribution) +
		len(context.registry.entities.common.stability_breakdown) +
		len(context.registry.events.common.stability_breakdown) +
		len(context.registry.metrics.common.stability_breakdown) +
		len(context.registry.metrics.instrument_breakdown) +
		len(context.registry.metrics.unit_breakdown) +
		len(context.registry.spans.common.stability_breakdown) +
		len(context.registry.spans.span_kind_breakdown)) >= 0

statsText: string
if _checkedMaps {
	statsText: """
		Resolved Telemetry Schema Stats:
		Registry
		- Attributes
		  - count: \(_attr.attribute_count)
		  - deprecated: \(_attr.deprecated_count)
		  - type breakdown:
		\((#CountLines & {counts: _attr.attribute_type_breakdown, byCount: true}).value)  - stability breakdown:
		\((#CountLines & {counts: _attr.stability_breakdown, byCount: false}).value)- Attribute Groups
		  TODO
		- Entities
		\((#SignalText & {stats: _entity.common}).value)
		  - entity identity length distribution:
		\(_entityLengths)- Events
		\((#SignalText & {stats: _events.common}).value)
		- Metrics
		\((#SignalText & {stats: _metrics.common}).value)
		  - instrument breakdown:
		\((#CountLines & {counts: _metrics.instrument_breakdown, byCount: true}).value)  - unit breakdown:
		\((#CountLines & {counts: _metrics.unit_breakdown, byCount: true}).value)- Spans
		\((#SignalText & {stats: _spans.common}).value)
		  - span kind breakdown:
		\((#CountLines & {counts: _spans.span_kind_breakdown, byCount: false, capitalize: true}).value)Refinements
		  TODO
		"""
}
