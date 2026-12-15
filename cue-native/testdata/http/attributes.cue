@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

// Ported from the upstream v2 resolver HTTP fixture.
registry: attributes: {
	"server.port": {
		type:      "int"
		stability: "stable"
		brief:     "Server port number."
		note: """
			When observed from the client side, and when communicating through an intermediary, `server.port` SHOULD represent the server port behind any intermediaries, for example proxies, if it's available.

			"""
		examples: [80, 8080, 443]
	}
	"network.protocol.name": {
		type:      "string"
		stability: "stable"
		brief:     "[OSI application layer](https://osi-model.com/application-layer/) or non-OSI equivalent."
		note:      "The value SHOULD be normalized to lowercase."
		examples: ["amqp", "http", "mqtt"]
	}
}
