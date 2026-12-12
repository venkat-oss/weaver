@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

registry: {
	attributes: {
		"app.cached": {
			type:      "boolean"
			stability: "stable"
			brief:     "Whether a response was cached."
			examples:  true
		}
		"app.bytes": {
			type:      "int"
			stability: "stable"
			brief:     "Number of bytes."
			examples: [-9223372036854775808, 9223372036854775807]
		}
		"app.ratio": {
			type:      "double"
			stability: "stable"
			brief:     "Observed ratio."
			examples: [0.25, 0.75]
		}
		"app.name": {
			type:      "string"
			stability: "stable"
			brief:     "Name of the app."
			examples:  "demo"
		}
	}
	metrics: "app.request.duration": {
		instrument:        "histogram"
		stability:         "stable"
		unit:              "s"
		brief:             "Duration of a request."
		requirement_level: "recommended"
		attributes: {
			"app.cached": {
				requirement_level: "recommended"
				examples: [true, false]
			}
			"app.bytes": requirement_level: "recommended"
			"app.ratio": {
				requirement_level: "recommended"
				examples:          0.5
			}
			"app.name": requirement_level: "recommended"
		}
	}
}
