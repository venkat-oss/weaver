@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

registry: {
	attribute_dependency: "https://provider.example/schemas/1.0.0"
	metrics: "root.hits": {
		instrument:        "counter"
		unit:              "{request}"
		brief:             "Root hits."
		stability:         "stable"
		requirement_level: "recommended"
		attributes: "demo.scope": {
			requirement_level: "required"
			note:              "Used by root."
		}
	}
}
