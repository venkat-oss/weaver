@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

registry: metric_import: {
	name:            "demo.hits"
	schema_url:      "https://left.example/schemas/1.0.0"
	peer_schema_url: "https://right.example/schemas/1.0.0"
	leaf_schema_url: "https://provider.example/schemas/1.0.0"
}
