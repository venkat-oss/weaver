@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

registry: {
	attributes: "app.region": {
		type:      "string"
		stability: "stable"
		brief:     "Deployment region."
		examples:  "eu"
	}
	metrics: {
		"app.throughput": {
			instrument: "gauge"
			stability:  "development"
			unit:       "1/s"
			brief:      "Request throughput."
		}
		"app.requests": {
			instrument: "counter"
			stability:  "stable"
			unit:       "{request}"
			brief:      "Completed requests."
			attributes: {
				"app.status": requirement_level: "required"
				"app.region": requirement_level: "required"
			}
		}
		"app.duration": {
			instrument: "histogram"
			stability:  "stable"
			unit:       "s"
			brief:      "Request duration."
			attributes: {
				"app.status": requirement_level: conditionally_required: "If the request completed."
				"app.region": requirement_level: "recommended"
			}
		}
		"app.alpha": {
			instrument: "counter"
			stability:  "stable"
			unit:       "1"
			brief:      "Additional counter for cardinality."
		}
	}
}
