@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

registry: entities: {
	"host": {
		stability: "stable"
		brief:     "Fixture host."
		identity: ["app.status", "app.region"]
	}
	"service": {
		stability: "stable"
		brief:     "Fixture service."
		identity: ["app.status"]
		annotations: dependency_resolution: exclude: false
	}
	"worker": {
		stability: "development"
		brief:     "Fixture worker."
		identity: ["app.region"]
	}
	"private.node": {
		stability: "stable"
		brief:     "Fixture private.node."
		identity: ["app.status"]
		annotations: dependency_resolution: exclude: true
	}
}
