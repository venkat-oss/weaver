@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

// Post-resolution policy: the presence of a declared attribute alone is
// allowed. A finding is attached to each metric that uses a forbidden key.
policy: close({
	forbidden_metric_attributes: [string]: true
})

_metrics: list.SortStrings([for n, _ in resolvedRegistry.metrics {n}])
_forbidden: list.SortStrings([for k, _ in policy.forbidden_metric_attributes {k}])
policyReport: {
	findings: [
		for n in _metrics
		for k in _forbidden
		if resolvedRegistry.metrics[n].attributes[k] != _|_ {
			{
				id:       "invalid_metric_attr"
				type:     "semconv_attribute"
				category: "attribute"
				group:    n
				attr:     k
			}
		},
	]
	passed: len(findings) == 0
}
