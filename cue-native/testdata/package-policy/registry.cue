@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

frontendRequirement: *"recommended" | "required"
backendRequirement:  *"recommended" | "required"

registry: {
	attributes: "demo.request.id": {
		type:      "string"
		stability: "stable"
		brief:     "Request identifier."
	}
	metrics: {
		for scope, requirement in {frontend: frontendRequirement, backend: backendRequirement, background: "recommended"} {
			("demo." + scope + ".duration"): {
				instrument:        "histogram"
				unit:              "s"
				stability:         "stable"
				brief:             "Duration of " + scope + " requests."
				requirement_level: "recommended"
				attributes: "demo.request.id": requirement_level: requirement
			}
		}
	}
}
