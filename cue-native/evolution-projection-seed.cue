@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

// Source resolution normally requires a nonempty registry. The isolated
// evolution projection uses only evolutionBaseline and evolutionHead;
// neither may derive from this inert validation seed.
registry: metrics: "evolution.projection.seed": {
	instrument: "gauge"
	unit:       "1"
	stability:  "development"
	brief:      "Inert evolution projection validator seed."
}
