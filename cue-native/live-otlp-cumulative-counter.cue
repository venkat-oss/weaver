@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

// A bounded transport lane, not a general metric projection. Reject any
// binding, context, or alternate instrument before opening the listener.
_liveOtlpCounterSupported: true & (len(materialized.metrics) == 1 &&
	len(resolvedRegistry.attributes.local) == 0 &&
	len([for row in materialized.metrics
		if row.instrument == "counter" && len(row.attributes) == 0 {row}
	]) == 1)

liveOtlpCumulativeCounterRegistry: {
	if _liveOtlpCounterSupported {
		liveMetricReplayRegistry
	}
}
