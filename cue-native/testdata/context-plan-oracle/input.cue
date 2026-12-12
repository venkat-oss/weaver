@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package replay

authored: {
	boundary:        "checkout-synthetic-stock-projection/v1"
	destination:     "offline-comparison-only"
	resourceService: "checkout-sidecar"
	scopeName:       "otel.checkout"
	scopeVersion:    "1.2.3"
	scopeSchema:     "https://example.test/checkout/scope/1"
	spanName:        "checkout-http"
	gaugeName:       "lab.checkout.gauge"
	gaugeUnit:       "1"
}
#ContextObservation: {
	...
	resource: attributes: [{name: "service.name", type: "string", value: "checkout-sidecar"}]
	scope: {
		name:                     "otel.checkout"
		version:                  "1.2.3"
		schema_url:               "https://example.test/checkout/scope/1"
		dropped_attributes_count: 0
		attributes: [{name: "scope.count", type: "int", value: 9007199254740993}]
	}
}
#GaugeObservation: {
	...
	kind: "gauge"
	name: "lab.checkout.gauge"
	unit: "1"
	point: {
		...
		end_time_unix_nano: 1765396800000000001
	}
}
observed: [
	#ContextObservation & {ordinal: 0, signal: {
		kind:      "span"
		name:      "checkout-http"
		span_kind: "internal"
		trace_id:  "000102030405060708090a0b0c0d0e0f"
		span_id:   "0303030303030303"
	}},
	#ContextObservation & {ordinal: 1, signal: #GaugeObservation & {
		point: value: {kind: "as_int", data: 9007199254740993}
	}},
	#ContextObservation & {ordinal: 2, signal: #GaugeObservation & {
		point: value: {kind: "as_double", data: 9007199254740992.0}
	}},
]
