@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package otlpplan

import (
	"encoding/json"
	"list"
	"struct"
)

// This optional adapter inverts one explicitly declared, reviewed metric-name
// map. A map with a converged target schema may be used forward but must not
// supply an inverse: post-rollout input cannot identify its original scope.
otlpForwardMapping: #Mapping
otlpInversePolicy: struct.MaxFields(2) & {
	version!: "otlp-metric-name-inverse-policy/v1"
	source_units!: {
		[#SchemaURL]: {
			[#Name]: string & =~"^.{0,64}$"
		} & struct.MinFields(1) & struct.MaxFields(16)
	} & struct.MinFields(1) & struct.MaxFields(8)
}
_inversePreflight: {
	targetURLs: [for _, route in otlpForwardMapping.scopes {route.target_schema_url}] & list.UniqueItems
	routes: [for from, route in otlpForwardMapping.scopes {
		target: route.target_schema_url & !=from
		targetNames: [for _, name in route.metric_names {name}] & list.UniqueItems
		units: [for name, _ in route.metric_names {otlpInversePolicy.source_units[from][name]}]
	}]
}

_inverseRoutes: {
	version: otlpForwardMapping.version
	scopes: {for sourceURL, route in otlpForwardMapping.scopes {
		"\(route.target_schema_url)": {
			target_schema_url: sourceURL
			metric_names: {for sourceName, targetName in route.metric_names {
				"\(targetName)": sourceName
			}}
		}
	}}
}

// Always use the existing checked planner for full post-rollout batches and
// never accept an alternate mapping if the declared inverse is unavailable.
otlpMapping: [if len(json.Marshal(otlpForwardMapping)) > 0 &&
	len(json.Marshal(otlpInversePolicy)) > 0 &&
	len(json.Marshal(_inversePreflight)) > 0 &&
	len(json.Marshal(_inverseRoutes)) > 0 {_inverseRoutes}][0]

// Reversing the scope schema would also label any scope-level attributes
// under the old schema. Do not promise that when this map only knows names.
// Require reviewed equal units for each admitted metric and no potentially
// schema-dependent scope attributes. Resource metadata uses its own URL.
_inverseAdmission: [for resource in otlpContextInput.resource_metrics for group in resource.scope_metrics {
	let inverse = _inverseRoutes.scopes[group.schema_url]
	if group.scope != _|_ {
		scope_attributes: group.scope.attributes & []
		scope_dropped_attributes: group.scope.dropped_attributes_count & 0
	}
	units: [for metric in group.metrics {
		metric.unit & otlpInversePolicy.source_units[inverse.target_schema_url][inverse.metric_names[metric.name]]
	}]
}]
otlpSchemaReversePlanJSON: [if len(json.Marshal(_inverseAdmission)) > 0 {
	json.Marshal(struct.MaxFields(3) & {
		kind:               "scoped-otlp-metric-name-inverse-candidate/v1"
		transportAdmission: false
		plan:               json.Unmarshal(otlpSchemaContextPlanJSON)
	})
}][0]
