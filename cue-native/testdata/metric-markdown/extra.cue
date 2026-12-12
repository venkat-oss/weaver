@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

registry: metrics: "rpc.server.duration": {
	instrument: "histogram"
	stability:  "stable"
	unit:       "s"
	brief:      "Duration of RPC server requests."
}
