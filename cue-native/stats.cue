@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"encoding/json"
	"list"
	"strings"
	"strconv"
)

// Stats group enums by cardinality, not member names.
#AttributeTypeLabel: {
	input: #NamedAttributeType
	value: input
} | {
	input: #EnumType
	let count = "\(len(input.members))"
	if len(count) >= 3 {value: "enum(card:\(count))"}
	if len(count) < 3 {value: "enum(card:\(strings.Repeat("0", 3-len(count)))\(count))"}
}
_attrTypeLabels: [for _, attr in resolvedRegistry.attributes.local {

	(#AttributeTypeLabel & {

		input: attr.type...
	}).value...
}]
_attrTypes: {
	for label in _attrTypeLabels {
		(label): len([for other in _attrTypeLabels if other == label {1}])
	}
}
_attrStability: {
	for _, a in resolvedRegistry.attributes.local {
		(a.stability): len([for _, b in resolvedRegistry.attributes.local if a.stability == b.stability {1}])
	}
}
_metricStability: {
	for _, m in resolvedRegistry.metrics {
		(m.stability): len([for _, n in resolvedRegistry.metrics if m.stability == n.stability {1}])
	}
}
_instruments: {
	for _, m in resolvedRegistry.metrics {
		(m.instrument): len([for _, n in resolvedRegistry.metrics if m.instrument == n.instrument {1}])
	}
}
_units: {
	for _, m in resolvedRegistry.metrics {
		(m.unit): len([for _, n in resolvedRegistry.metrics if m.unit == n.unit {1}])
	}
}
_metricCount: len([for _, m in resolvedRegistry.metrics {

	m...
}])
_metricNotesCount: len([for _, metric in resolvedRegistry.metrics for field, note in metric if field == "note" && note != "" {1}])
_attrCount: len([for _, a in resolvedRegistry.attributes.local {

	a...
}])

_spanStability: {
	for _, span in resolvedRegistry.spans {
		(span.stability): len([for _, other in resolvedRegistry.spans if span.stability == other.stability {1}])
	}
}
_spanKinds: {
	for _, span in resolvedRegistry.spans {
		(span.kind): len([for _, other in resolvedRegistry.spans if span.kind == other.kind {1}])
	}
}
_spanTextKinds: {
	for kind, count in _spanKinds {

		(strings.ToUpper(strings.SliceRunes(kind, 0, 1)) + strings.SliceRunes(kind, 1, len(kind))): count...
	}
}
_spanCommon: {
	count: len([for _, span in resolvedRegistry.spans {

		span...
	}])
	stability_breakdown: _spanStability
	deprecated_count:    0
	total_with_note:     len([for _, span in resolvedRegistry.spans for k, _ in span if k == "note" {1}])
}

_eventStability: {
	for _, event in resolvedRegistry.events {
		(event.stability): len([for _, other in resolvedRegistry.events if event.stability == other.stability {1}])
	}
}
_eventNames: list.SortStrings([for name, _ in resolvedRegistry.events {

	name...
}])
_eventCommon: {
	count:               len(_eventNames)
	stability_breakdown: _eventStability
	deprecated_count:    0
	total_with_note:     len([for _, event in resolvedRegistry.events for k, _ in event if k == "note" {1}])
}

_entityTypesForStats: list.SortStrings([for name, _ in resolvedRegistry.entities {

	name...
}])
_entityStability: {
	for _, entity in resolvedRegistry.entities {
		(entity.stability): len([for _, other in resolvedRegistry.entities if entity.stability == other.stability {1}])
	}
}
_entityLengthCounts: {
	for _, entity in resolvedRegistry.entities {
		("\(len(entity.identity))"): len([for _, other in resolvedRegistry.entities if len(entity.identity) == len(other.identity) {1}])
	}
}
_entityLengthLabels: [for size in list.Sort([for key, _ in _entityLengthCounts {strconv.Atoi(key)}], list.Ascending) {"\(size)"}]
_entityCommon: {
	count:               len(_entityTypesForStats)
	stability_breakdown: _entityStability
	deprecated_count:    0
	total_with_note:     len([for _, entity in resolvedRegistry.entities for k, _ in entity if k == "note" {1}])
}

#Lines: {
	counts: [string]: int
	sortByCount: bool
	let keys = list.SortStrings([for k, _ in counts {

		k...
	}])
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
	  - count: \(_entityCommon.count)
	  - deprecated: 0
	  - stability breakdown:
	\((#Lines & {counts: _entityStability, sortByCount: false}).value)  - total with note: \(_entityCommon.total_with_note)
	  - entity identity length distribution:
	\(strings.Join([for size in _entityLengthLabels {"      - \(size): \(_entityLengthCounts[size])\n"}], ""))- Events
	  - count: \(_eventCommon.count)
	  - deprecated: 0
	  - stability breakdown:
	\((#Lines & {counts: _eventStability, sortByCount: false}).value)  - total with note: \(_eventCommon.total_with_note)
	- Metrics
	  - count: \(_metricCount)
	  - deprecated: 0
	  - stability breakdown:
	\((#Lines & {counts: _metricStability, sortByCount: false}).value)  - total with note: \(_metricNotesCount)
	  - instrument breakdown:
	\((#Lines & {counts: _instruments, sortByCount: true}).value)  - unit breakdown:
	\((#Lines & {counts: _units, sortByCount: true}).value)- Spans
	  - count: \(_spanCommon.count)
	  - deprecated: 0
	  - stability breakdown:
	\((#Lines & {counts: _spanStability, sortByCount: false}).value)  - total with note: \(_spanCommon.total_with_note)
	  - span kind breakdown:
	\((#Lines & {counts: _spanTextKinds, sortByCount: true}).value)Refinements
	  TODO
	"""

_attributeGroupCommon: {
	count:               len(_publicAttributeGroupIDs)
	stability_breakdown: {}
	deprecated_count:    0
	total_with_note:     0
}

_statsMetricNames: list.SortStrings([for name, _ in resolvedRegistry.metrics {

	name...
}])

statsStructured: {
	version: "v2"
	registry: {
		attributes: {
			attribute_count:          _attrCount
			attribute_type_breakdown: _attrTypes
			stability_breakdown:      _attrStability
			deprecated_count:         0
		}
		metrics: {
			common: {
				count:               _metricCount
				stability_breakdown: _metricStability
				deprecated_count:    0
				total_with_note:     _metricNotesCount
			}
			metric_names:         _statsMetricNames
			instrument_breakdown: _instruments
			unit_breakdown:       _units
		}
		spans: {
			common:              _spanCommon
			span_kind_breakdown: _spanKinds
		}
		events: {
			common:      _eventCommon
			event_names: _eventNames
		}
		entities: {
			common:                              _entityCommon
			entity_types:                        _entityTypesForStats
			entity_identity_length_distribution: _entityLengthCounts
		}
		attribute_groups: common: _attributeGroupCommon
	}
	refinements: {}
}

statsJsonLine: json.Marshal(statsStructured)
