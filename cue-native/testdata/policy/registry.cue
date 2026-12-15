@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

registry: {
	attributes: "my.attr": {
		type:      "string"
		stability: "stable"
		brief:     "A test attribute."
	}
	metrics: "my.metric": {
		instrument:        "histogram"
		unit:              "s"
		stability:         "stable"
		brief:             "Duration of a test operation."
		requirement_level: "recommended"
		attributes: {}
	}
}
