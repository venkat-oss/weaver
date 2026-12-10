// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

policyBaselineFacts: #PolicyBaselineFacts & {
	span_types: list.SortStrings([for name, _ in resolvedRegistry.spans {name}])
	metrics: close({
		for name, metric in resolvedRegistry.metrics {
			(name): {
				stability:  metric.stability
				instrument: metric.instrument
				unit:       metric.unit
				non_opt_in_bindings: (#MetricNonOptInBindings & {input: metric}).keys
			}
		}
	})
}
