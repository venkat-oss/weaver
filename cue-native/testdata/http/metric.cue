@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

registry: metrics: "http.server.request.duration": {
	instrument:        "histogram"
	unit:              "s"
	stability:         "stable"
	brief:             "Duration of HTTP server requests."
	requirement_level: "recommended"
	attributes: {
		"server.port": {
			requirement_level: "opt_in"
			note: """
				See [Setting `server.address` and `server.port` attributes](/docs/http/http-spans.md#setting-serveraddress-and-serverport-attributes).
				> **Warning**
				> Since this attribute is based on HTTP headers, opting in to it may allow an attacker
				> to trigger cardinality limits, degrading the usefulness of the metric.

				"""
		}
		"network.protocol.name": {
			examples: ["http", "spdy"]
			requirement_level: conditionally_required: "If not `http` and `network.protocol.version` is set."
		}
	}
}
