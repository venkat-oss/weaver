@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

registry: {
	attributes: {
		"host.id": {type: "string", stability: "stable", brief: "Host ID.", examples: "example"}
		"service.name": {type: "string", stability: "stable", brief: "Service name.", examples: "checkout"}
	}
	entities: {
		host: {
			stability: "stable"
			brief:     "Host."
			identity: ["host.id"]
			description: "service.name": requirement_level: "recommended"
		}
		service: {
			stability: "stable"
			brief:     "A service."
			identity: ["service.name"]
		}
	}
	events: "app.completed": {
		stability: "stable"
		brief:     "Completion."
		attributes: "service.name": requirement_level: "required"
		entity_associations: ["host"]
	}
	event_refinements: {
		"app.cleared": {ref: "app.completed", entity_associations: []}
		"app.inherited": ref: "app.completed"
		"app.replaced": {ref: "app.completed", entity_associations: ["service"], brief: "Completion reported by a service."}
	}
	metrics: "app.requests": {
		instrument:        "counter"
		unit:              "{request}"
		brief:             "Requests."
		stability:         "stable"
		requirement_level: "recommended"
		entity_associations: [{all_of: ["host", {one_of: ["service", "host"]}]}]
	}
	spans: "app.request": {
		kind: "server"
		name: note: "Request."
		brief:             "Request span."
		stability:         "stable"
		requirement_level: "recommended"
		entity_associations: ["service"]
	}
}
