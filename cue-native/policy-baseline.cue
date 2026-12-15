@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

policyBaselineFacts: #PolicyBaselineFacts & {
	entities: (#ProjectPolicyEntityFacts & {input: resolvedRegistry.entities}).value
	attribute_groups: (#ProjectPolicyAttributeGroupFacts & {input: resolvedRegistry}).value
	events: (#ProjectPolicyEventFacts & {input: resolvedRegistry.events}).value
	attributes: (#ProjectPolicyAttributeFacts & {input: resolvedRegistry.attributes.local}).value
	spans: (#ProjectPolicySpanFacts & {input: resolvedRegistry.spans}).value
	span_types: list.SortStrings([for name, _ in resolvedRegistry.spans {name}])
	metrics: close({
		for name, metric in resolvedRegistry.metrics {
			(name): {
				stability:  metric.stability
				instrument: metric.instrument
				unit:       metric.unit
				stable_bindings: (#MetricStableBindings & {input: metric}).keys
				non_opt_in_bindings: (#MetricNonOptInBindings & {input: metric}).keys
			}
		}
	})
}
