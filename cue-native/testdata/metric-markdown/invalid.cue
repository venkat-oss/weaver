@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

registry: metrics: "../unsafe": {
	instrument: "counter"
	stability:  "stable"
	unit:       "{request}"
	brief:      "Invalid metric name."
}
