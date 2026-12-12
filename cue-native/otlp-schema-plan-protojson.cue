@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package otlpplan

import (
	"encoding/json"
	"list"
	"struct"
)

// Canonical quoted decimal tokens only. The legacy normalized input continues
// to accept exact JSON integers; it is not this wire-facing input contract.
#SignedDecimal: string & =~"^(0|-?[1-9][0-9]{0,18})$"
#NanosDecimal:  string & =~"^(0|[1-9][0-9]{0,19})$"

#ProtoAttribute: struct.MaxFields(2) & {
	key!: #Text
	value!: struct.MaxFields(1) & ({stringValue!: string} | {intValue!: #SignedDecimal})
}
#ProtoAttributes: [...#ProtoAttribute] & list.MaxItems(16)
#ProtoResource: struct.MaxFields(1) & {attributes!: #ProtoAttributes}
#ProtoScope: struct.MaxFields(4) & {
	name!:                   #Text
	version!:                string
	attributes!:             #ProtoAttributes
	droppedAttributesCount!: #U32
}
#ProtoPoint: struct.MaxFields(2) & {
	timeUnixNano!: #NanosDecimal
	asInt!:        #SignedDecimal
}
#ProtoMetric: struct.MaxFields(3) & {
	name!: #Name
	unit!: string
	gauge!: struct.MaxFields(1) & {dataPoints!: [#ProtoPoint]}
}
#ProtoScopeMetrics: (*(struct.MaxFields(2) & {scope?: _|_}) | struct.MaxFields(3) & {scope!: #ProtoScope}) & {
	schemaUrl!: #SchemaURL
	metrics!: [#ProtoMetric, ...#ProtoMetric] & list.MaxItems(8)
}
#ProtoResourceMetrics: struct.MaxFields(3) & {
	resource!:  #ProtoResource
	schemaUrl!: #SchemaURL
	scopeMetrics!: [#ProtoScopeMetrics, ...#ProtoScopeMetrics] & list.MaxItems(8)
}
#ProtoRequest: struct.MaxFields(1) & {
	resourceMetrics!: [#ProtoResourceMetrics, ...#ProtoResourceMetrics] & list.MaxItems(4)
}
otlpProtoJSON: #ProtoRequest

#NormalizeAttribute: {
	in: #ProtoAttribute
	out: {
		name: in.key
		if in.value.stringValue != _|_ {
			type:  "string"
			value: in.value.stringValue
		}
		if in.value.intValue != _|_ {
			type:  "int"
			value: json.Unmarshal(in.value.intValue) & #I64
		}
	}
}

_protoNormalized: {
	resource_metrics: [for parentGroup in otlpProtoJSON.resourceMetrics {
		schema_url: parentGroup.schemaUrl
		resource: attributes: [for attr in parentGroup.resource.attributes {(#NormalizeAttribute & {in: attr}).out}]
		scope_metrics: [for group in parentGroup.scopeMetrics {
			schema_url: group.schemaUrl
			if group.scope != _|_ {
				scope: {
					name:                     group.scope.name
					version:                  group.scope.version
					dropped_attributes_count: group.scope.droppedAttributesCount
					attributes: [for attr in group.scope.attributes {(#NormalizeAttribute & {in: attr}).out}]
				}
			}
			metrics: [for metric in group.metrics {
				let sample = metric.gauge.dataPoints[0]
				name: metric.name
				unit: metric.unit
				point: {
					end_time_unix_nano: json.Unmarshal(sample.timeUnixNano) & #U64
					value: {kind: "as_int", data: json.Unmarshal(sample.asInt) & #I64}
				}
			}]
		}]
	}]
}

// No alternate write or result path: reuse the original typed plan authority.
otlpContextInput: [if len(json.Marshal(otlpProtoJSON)) > 0 &&
	len(json.Marshal(_protoNormalized)) > 0 {_protoNormalized}][0]
