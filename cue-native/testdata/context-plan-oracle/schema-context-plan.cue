@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package replay

import (
	"encoding/json"
	"list"
	"struct"
)

// Closed synthetic schema authorities used only by this offline proof.
// The same input metric name is mapped differently by A and B.
#A:           "https://example.test/telemetry/a/1.0.0"
#B:           "https://example.test/telemetry/b/1.0.0"
#ScopeSchema: #A | #B
#Routes: {
	(#A): {schema_url: "https://example.test/telemetry/a/2.0.0", metric: "demo.a.current"}
	(#B): {schema_url: "https://example.test/telemetry/b/2.0.0", metric: "demo.b.current"}
}
#AnyText: string & !=""
#I64:     int & >=-9223372036854775808 & <=9223372036854775807
#U64:     int & >=0 & <=18446744073709551615

#Resource: struct.MaxFields(1) & {
	attributes!: [struct.MaxFields(3) & {name!: "service.name", type!: "string", value!: #AnyText}]
}
#InstrumentationScope: struct.MaxFields(4) & {
	name!:                     #AnyText
	version!:                  #AnyText
	dropped_attributes_count!: 0
	attributes!: [struct.MaxFields(3) & {name!: "scope.count", type!: "int", value!: #I64}]
}
#Metric: struct.MaxFields(3) & {
	name!: "demo.current"
	unit!: "1"
	point!: struct.MaxFields(2) & {
		end_time_unix_nano!: #U64
		value!: struct.MaxFields(2) & {kind!: "as_int", data!: #I64}
	}
}
#ScopeMetrics: (*(struct.MaxFields(2) & {scope?: _|_}) | struct.MaxFields(3) & {scope!: #InstrumentationScope}) & {
	// An omitted scope object can carry an explicit known schema URL. A
	// present scope with missing/empty URL still has no admitted schema.
	schema_url!: #ScopeSchema
	metrics!: [#Metric, ...#Metric] & list.MaxItems(8)
}
#ResourceMetrics: struct.MaxFields(3) & {
	resource!:   #Resource
	schema_url!: #A
	scope_metrics!: [#ScopeMetrics, ...#ScopeMetrics] & list.MaxItems(8)
}
#Request: struct.MaxFields(1) & {
	resource_metrics!: [#ResourceMetrics, ...#ResourceMetrics] & list.MaxItems(4)
}

otlpContextInput: #Request

// Force the complete bounded input concrete before exposing an expression.
// The view deliberately retains resource/scope separately by array ordinal
// and never consults the resource schema to choose a metric mapping.
if len(json.Marshal(otlpContextInput)) > 0 {
	otlpSchemaContextPlan: {
		kind:               "scoped-otlp-metric-evolution-plan/v1"
		transportAdmission: false
		resource_metrics: [for ri, group in otlpContextInput.resource_metrics {
			ordinal:    ri
			schema_url: group.schema_url
			resource:   group.resource
			scope_metrics: [for si, child in group.scope_metrics {
				let route = #Routes[child.schema_url]
				ordinal:           si
				schema_url:        child.schema_url
				target_schema_url: route.schema_url
				if child.scope != _|_ {
					scope: child.scope
				}
				metrics: [for mi, sample in child.metrics {
					ordinal:     mi
					name:        sample.name
					target_name: route.metric
					unit:        sample.unit
					point:       sample.point
				}]
			}]
		}]
	}
}
