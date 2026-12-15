@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package stats

import (
	"list"
	"strconv"
	"strings"
)

#Count: int & >=0
#Counts: [string]: #Count
#Common: {
	count:                    #Count
	total_attribute_count:    #Count
	total_with_prefix:        #Count
	total_with_note:          #Count
	deprecated_count:         #Count
	stability_breakdown:      #Counts
	attribute_card_breakdown: #Counts
}
#Variant: {
	common_stats:          #Common
	metric_names?:         [...string]
	unit_breakdown?:       #Counts
	instrument_breakdown?: #Counts
	span_kind_breakdown?:  #Counts
}
#Labels: {attribute_group: "AttributeGroup", event: "Event", span: "Span", metric: "Metric", entity: "Entity", scope: "Scope", undefined: "Undefined", metric_group: "MetricGroup"}
context: {version: "v1", registry_stats: [...{group_count: #Count, group_breakdown: [string]: [string]: #Variant, ...}], catalog_stats: {
	attribute_count:             #Count
	attribute_type_breakdown:    #Counts
	requirement_level_breakdown: #Counts
	stability_breakdown:         #Counts
	deprecated_count:            #Count
}}
#Lines: {
	rows:  #Counts
	width: int
	cap:   *false | bool
	keys: list.Sort([for k, _ in rows {
		k...
	}], {x: string, y: string, less: strings.ToLower(x) < strings.ToLower(y) || (strings.ToLower(x) == strings.ToLower(y) && x < y)})
	value: [for k in keys {
		let key = {if !cap {
			v: k...
		}, if cap {v: strings.ToUpper(strings.SliceRunes(k, 0, 1)) + strings.SliceRunes(k, 1, len(k))}}
		"\(strings.Repeat(" ", width))- \(key.v): \(rows[k])"
	}]
}
#GroupLines: {
	variant: #Variant
	label:   string
	let g = variant
	let c = g.common_stats
	let keys = list.Sort([for k, _ in c.attribute_card_breakdown {strconv.Atoi(k)}], list.Ascending)
	lines: list.Concat([
		["    - \(c.count) \(label)s",
			"      - Total number of attributes: \(c.total_attribute_count)",
			"        - [(attributes card: frequency), ...]: [\(strings.Join([for n in keys {"\(n): \(c.attribute_card_breakdown["\(n)"])"}], ", "))]"],
		[if c.count > 0 {"      - Number of group with a prefix: \(c.total_with_prefix) (\(div(c.total_with_prefix*100, c.count))%)"},
			if c.count > 0 {"      - Number of group with a note: \(c.total_with_note) (\(div(c.total_with_note*100, c.count))%)"}],
		[if len(c.stability_breakdown) > 0 {"      - Stability breakdown (\(div(list.Sum([for _, v in c.stability_breakdown {
			v...
		}])*100, c.count))%):"}],
		(#Lines & {rows: c.stability_breakdown, width: 8}).value,
		[if c.deprecated_count > 0 {"      - Total number of deprecated groups: \(c.deprecated_count) (\(div(c.deprecated_count*100, c.count))%)"}],
		[if g.metric_names != _|_ {"      - Distinct number of metric names: \(len(g.metric_names))"}, if g.instrument_breakdown != _|_ {"      - Instrument breakdown:"}],
		list.Concat([if g.instrument_breakdown != _|_ {
			(#Lines & {
				rows:  g.instrument_breakdown...
				width: 8
			}).value...
		}]),
		[if g.unit_breakdown != _|_ {"      - Unit breakdown:"}],
		list.Concat([if g.unit_breakdown != _|_ {
			(#Lines & {
				rows:  g.unit_breakdown...
				width: 8
			}).value...
		}]),
		[if g.span_kind_breakdown != _|_ {"      - Span kind breakdown:"}],
		list.Concat([if g.span_kind_breakdown != _|_ {
			(#Lines & {
				rows:  g.span_kind_breakdown...
				width: 8
				cap:   true
			}).value...
		}]),
	])
}
_total: list.Sum([0, for r in context.registry_stats for k, v in r.group_breakdown if k != "undefined" {
	v[#Labels[k]].common_stats.total_attribute_count...
}])
_c: context.catalog_stats
statsText: strings.Join(list.Concat([
	["Resolved Telemetry Schema Stats:"],
	list.Concat([for r in context.registry_stats {list.Concat([
		["Registry", "  - \(r.group_count) groups"],
		list.Concat([for k in list.SortStrings([for key, _ in r.group_breakdown {
			key...
		}]) {
			(#GroupLines & {
				variant: r.group_breakdown[k][#Labels[k]]...
				label:   #Labels[k]...
			}).lines...
		}]),
	])}]),
	["Shared Catalog (after resolution and deduplication):",
		if _total > 0 {"  - Number of deduplicated attributes: \(_c.attribute_count) (\(div(_c.attribute_count*100, _total))%)"},
		"    - Attribute types breakdown:"],
	(#Lines & {rows: _c.attribute_type_breakdown, width: 6}).value,
	["    - Requirement levels breakdown:"],
	(#Lines & {rows: _c.requirement_level_breakdown, width: 6}).value,
	[if len(_c.stability_breakdown) > 0 {"    - Stability breakdown (\(div(list.Sum([for _, v in _c.stability_breakdown {
		v...
	}])*100, _c.attribute_count))%):"}],
	(#Lines & {rows: _c.stability_breakdown, width: 6}).value,
	[if _c.deprecated_count > 0 {"    - Total number of deprecated attributes: \(_c.deprecated_count) (\(div(_c.deprecated_count*100, _c.attribute_count))%)"}],
]), "\n") + "\n"
