@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

registry: {
	attributes: "app.status": {
		type:      "string"
		stability: "stable"
		brief:     "Result of the operation."
		examples: ["succeeded", "failed"]
	}
	events: {
		"app.completed": {
			stability: "stable"
			brief:     "An operation completed."
			note:      "Emitted once per attempt."
			attributes: "app.status": {
				requirement_level: "required"
				examples:          "succeeded"
			}
		}
		"app.started": {
			stability:         "development"
			brief:             "An operation started."
			requirement_level: "opt_in"
		}
	}
}
