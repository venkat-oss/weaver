// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"list"
	"strings"
)

_attrTypes: {
	for _, a in registry.attributes {
		(a.type): len([for _, b in registry.attributes if a.type == b.type {1}])
	}
}
_attrStability: {
	for _, a in registry.attributes {
		(a.stability): len([for _, b in registry.attributes if a.stability == b.stability {1}])
	}
}
_metricStability: {
	for _, m in registry.metrics {
		(m.stability): len([for _, n in registry.metrics if m.stability == n.stability {1}])
	}
}
_instruments: {
	for _, m in registry.metrics {
		(m.instrument): len([for _, n in registry.metrics if m.instrument == n.instrument {1}])
	}
}
_units: {
	for _, m in registry.metrics {
		(m.unit): len([for _, n in registry.metrics if m.unit == n.unit {1}])
	}
}
_metricCount: len([for _, m in registry.metrics {m}])
_attrCount: len([for _, a in registry.attributes {a}])

#Lines: {
	counts: [string]: int
	sortByCount: bool
	let keys = list.SortStrings([for k, _ in counts {k}])
	let byCount = list.Sort(keys, {x: string, y: string, less: counts[x] > counts[y] || (counts[x] == counts[y] && x < y)})
	value: strings.Join([for k in (ifSort.result) {"    - \(k): \(counts[k])\n"}], "")
	ifSort: {
		if sortByCount {result: byCount}
		if !sortByCount {result: keys}
	}
}

statsText: """
	Resolved Telemetry Schema Stats:
	Registry
	- Attributes
	  - count: \(_attrCount)
	  - deprecated: 0
	  - type breakdown:
	\((#Lines & {counts: _attrTypes, sortByCount: true}).value)  - stability breakdown:
	\((#Lines & {counts: _attrStability, sortByCount: false}).value)- Attribute Groups
	  TODO
	- Entities
	  - count: 0
	  - deprecated: 0
	  - stability breakdown:
	  - total with note: 0
	  - entity identity length distribution:
	- Events
	  - count: 0
	  - deprecated: 0
	  - stability breakdown:
	  - total with note: 0
	- Metrics
	  - count: \(_metricCount)
	  - deprecated: 0
	  - stability breakdown:
	\((#Lines & {counts: _metricStability, sortByCount: false}).value)  - total with note: 0
	  - instrument breakdown:
	\((#Lines & {counts: _instruments, sortByCount: true}).value)  - unit breakdown:
	\((#Lines & {counts: _units, sortByCount: true}).value)- Spans
	  - count: 0
	  - deprecated: 0
	  - stability breakdown:
	  - total with note: 0
	  - span kind breakdown:
	Refinements
	  TODO
	"""
