@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

registry: spans: {
	"http.example": {
		kind: "server"
		name: note: "HTTP request."
		stability: "stable"
		brief:     "Server span."
		attributes: {}
	}
	"internal.task": {
		kind: "internal"
		name: note: "Task."
		stability: "development"
		brief:     "Internal task."
		attributes: {}
	}
	"http.alpha": {
		kind: "server"
		name: note: "Another HTTP request."
		stability: "stable"
		brief:     "Second server span."
		attributes: {}
	}
}
