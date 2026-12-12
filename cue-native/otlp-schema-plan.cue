@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package otlpplan

import (
	"encoding/json"
	"list"
	"struct"
)

#Text:      string & =~"^.{1,256}$"
#Name:      string & =~"^[A-Za-z][A-Za-z0-9_.-]{0,127}$"
#SchemaURL: string & =~"^https://[A-Za-z0-9.-]+(/[A-Za-z0-9._~-]+)*/[0-9]+[.][0-9]+[.][0-9]+$" & =~"^.{1,512}$"
#I64:       int & >=-9223372036854775808 & <=9223372036854775807
#U64:       int & >=0 & <=18446744073709551615
#U32:       int & >=0 & <=4294967295

#Attribute: struct.MaxFields(3) & {
	name!:  #Text
	type!:  "string"
	value!: string & =~"^.{0,256}$"
} | struct.MaxFields(3) & {
	name!:  #Text
	type!:  "int"
	value!: #I64
}
#Attributes: [...#Attribute] & list.MaxItems(16)
#Scope: struct.MaxFields(4) & {
	name!:                     #Text
	version!:                  string & =~"^.{0,256}$"
	dropped_attributes_count!: #U32
	attributes!:               #Attributes
}
#Resource: (*(struct.MaxFields(1) & {dropped_attributes_count?: _|_}) | struct.MaxFields(2) & {dropped_attributes_count!: #U32}) & {
	attributes!: #Attributes
}
#Metric: struct.MaxFields(3) & {
	name!: #Name
	unit!: string & =~"^.{0,64}$"
	point!: struct.MaxFields(2) & {
		end_time_unix_nano!: #U64
		value!: struct.MaxFields(2) & {kind!: "as_int", data!: #I64}
	}
}
#ScopeMetrics: (*(struct.MaxFields(2) & {scope?: _|_}) | struct.MaxFields(3) & {scope!: #Scope}) & {
	schema_url!: #SchemaURL
	metrics!: [#Metric, ...#Metric] & list.MaxItems(8)
}
#ResourceMetrics: struct.MaxFields(3) & {
	resource!:   #Resource
	schema_url!: #SchemaURL
	scope_metrics!: [#ScopeMetrics, ...#ScopeMetrics] & list.MaxItems(8)
}
#Request: struct.MaxFields(1) & {
	resource_metrics!: [#ResourceMetrics, ...#ResourceMetrics] & list.MaxItems(4)
}
#Route: struct.MaxFields(2) & {
	target_schema_url!: #SchemaURL
	metric_names!: {
		[#Name]: #Name
	} & struct.MinFields(1) & struct.MaxFields(16)
}
#Mapping: struct.MaxFields(2) & {
	version!: "otlp-metric-name-map/v1"
	scopes!: {
		[#SchemaURL]: #Route
	} & struct.MinFields(1) & struct.MaxFields(8)
}

otlpContextInput: #Request
otlpMapping:      #Mapping

// Evaluate the whole input, map and result before exposing any output.
// Resource URLs are copied, never used for route lookup. Ordinals preserve
// grouping even for identical resource/scope metadata at different positions.
// A rename may keep its metric identity, but the same route cannot
// alias two names; unused routes are checked too. No semver order inferred.
_checks: [for from, route in otlpMapping.scopes {
	target: route.target_schema_url & !=from
	target_names: [for _, value in route.metric_names {value}] & list.UniqueItems
}]
_plan: {
	kind:               "scoped-otlp-metric-evolution-plan/v1"
	mapping_version:    otlpMapping.version
	transportAdmission: false
	resource_metrics: [for ri, group in otlpContextInput.resource_metrics {
		ordinal:    ri
		schema_url: group.schema_url
		resource:   group.resource
		scope_metrics: [for si, child in group.scope_metrics {
			let route = otlpMapping.scopes[child.schema_url]
			ordinal:           si
			schema_url:        child.schema_url
			target_schema_url: route.target_schema_url
			if child.scope != _|_ {
				scope: child.scope
			}
			metrics: [for mi, sample in child.metrics {
				ordinal:     mi
				name:        sample.name
				target_name: route.metric_names[sample.name]
				unit:        sample.unit
				point:       sample.point
			}]
		}]
	}]
}
// Single concrete export; caller data cannot supply a plan when checks fail.
otlpSchemaContextPlanJSON: [if len(json.Marshal(otlpContextInput)) > 0 &&
	len(json.Marshal(otlpMapping)) > 0 &&
	len(json.Marshal(_checks)) > 0 &&
	len(json.Marshal(_plan)) > 0 {json.Marshal(_plan)}][0]
