@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

input: _
moreMetrics: {
	file_format: input.file_format
	attributes: list.Concat([input.attributes, [{
		key:       "example.retry_count"
		type:      "int"
		stability: "development"
		brief:     "Number of retries."
	}]])
	metrics: list.Concat([input.metrics, [{
		name:              "example.retry.duration"
		instrument:        "histogram"
		unit:              "ms"
		stability:         "development"
		brief:             "Duration of a retry."
		requirement_level: "recommended"
		attributes: [{ref: "example.retry_count", requirement_level: "required"}]
	}]])
}
