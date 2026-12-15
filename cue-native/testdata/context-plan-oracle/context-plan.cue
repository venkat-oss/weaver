@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package replay

import (
	"encoding/json"
	"strings"
	"list"
	"time"
)

#I64: int & >=-9223372036854775808 & <=9223372036854775807
#U64: int & >=0 & <=18446744073709551615
#Resource: {
	attributes!: [{name!: "service.name", type!: "string", value!: string & !=""}]
}
#Scope: {
	name!:                     string & !=""
	version!:                  string & !=""
	schema_url!:               =~"^https://"
	dropped_attributes_count!: 0
	attributes!: [{name!: "scope.count", type!: "int", value!: #I64}]
}
#Span: {
	kind!:      "span"
	name!:      string & !=""
	span_kind!: "internal"
	trace_id!:  =~"^[0-9a-f]{32}$"
	span_id!:   =~"^[0-9a-f]{16}$"
}
#Gauge: {
	kind!: "gauge"
	name!: string & !=""
	unit!: string & !=""
	point!: {
		end_time_unix_nano!: #U64
		value!: {
			kind!: "as_int"
			data!: #I64
		} | {
			kind!: "as_double"
			data!: float
		}
	}
}
#Occurrence: {
	ordinal!:  int & >=0
	resource!: #Resource
	scope!:    #Scope
	signal!:   #Span | #Gauge
}
#Authority: {
	boundary!:        "checkout-synthetic-stock-projection/v1"
	destination!:     "offline-comparison-only"
	resourceService!: string & !=""
	scopeName!:       string & !=""
	scopeVersion!:    string & !=""
	scopeSchema!:     =~"^https://"
	spanName!:        string & !=""
	gaugeName!:       string & !=""
	gaugeUnit!:       string & !=""
}
authored: #Authority
observed: [...]
_validated: [for row in observed {#Occurrence & row}]
// Materialize validated observations before unifying authored selectors.
_expectedContext: {
	resource: attributes: [{value: authored.resourceService}]
	scope: {
		name:       authored.scopeName
		version:    authored.scopeVersion
		schema_url: authored.scopeSchema
	}
}
_planRows: json.Unmarshal(json.Marshal(_validated)) & [
	_expectedContext & {ordinal: 0, signal: {kind: "span", name: authored.spanName}},
	_expectedContext & {ordinal: 1, signal: {kind: "gauge", name: authored.gaugeName, unit: authored.gaugeUnit, point: value: kind: "as_int"}},
	_expectedContext & {ordinal: 2, signal: {kind: "gauge", name: authored.gaugeName, unit: authored.gaugeUnit, point: value: kind: "as_double"}},
]
plan: {
	authority:          authored
	verdict:            "ready"
	transportAdmission: false
	occurrences:        _planRows
	stockProjection: list.Concat([for row in _planRows {[
		{resource: row.resource},
		{instrumentation_scope: row.scope},
		if row.signal.kind == "span" {
			span: {
				name:     row.signal.name
				kind:     row.signal.span_kind
				trace_id: row.signal.trace_id
				span_id:  row.signal.span_id
			}
		},
		if row.signal.kind == "gauge" {
			metric: {
				name:       row.signal.name
				unit:       row.signal.unit
				instrument: "gauge"
				value:      row.signal.point.value.data
				end_time:   strings.TrimSuffix(time.Unix(div(row.signal.point.end_time_unix_nano, 1000000000), mod(row.signal.point.end_time_unix_nano, 1000000000)), "Z") + "+00:00"
			}
		},
	]}])
}
