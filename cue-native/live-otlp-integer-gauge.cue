@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

// The bounded OTLP lane has no resource, scope, or point attributes and
// projects only local gauges. Do not silently discard registry bindings.
_liveOtlpGaugeSupported: true & (len(materialized.metrics) == 1 &&
	len(resolvedRegistry.attributes.local) == 0 &&
	len([for row in materialized.metrics
		if row.instrument == "gauge" && len(row.attributes) == 0 {row}
	]) == 1)

liveOtlpIntegerGaugeRegistry: {
	if _liveOtlpGaugeSupported {
		liveMetricReplayRegistry
	}
}
