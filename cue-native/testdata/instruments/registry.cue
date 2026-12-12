@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

registry: metrics: {
	"app.active": {
		instrument:        "updowncounter"
		stability:         "stable"
		unit:              "{request}"
		brief:             "Active requests."
		requirement_level: "opt_in"
	}
	"app.completed": {
		instrument: "counter"
		stability:  "stable"
		unit:       "{request}"
		brief:      "Completed requests."
	}
	"app.duration": {
		instrument: "histogram"
		stability:  "stable"
		unit:       "s"
		brief:      "Request duration."
	}
	"app.temperature": {
		instrument: "gauge"
		stability:  "development"
		unit:       "Cel"
		brief:      "Temperature."
	}
}
