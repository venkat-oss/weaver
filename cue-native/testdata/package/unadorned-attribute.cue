@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

registry: {
	attributes: "example.retry_count": {
		type:      "int"
		stability: "development"
		brief:     "Number of retries."
	}
	metrics: "example.retry.duration": {
		instrument:        "histogram"
		unit:              "ms"
		stability:         "development"
		brief:             "Duration of a retry."
		requirement_level: "recommended"
		attributes: "example.retry_count": requirement_level: "required"
	}
}
