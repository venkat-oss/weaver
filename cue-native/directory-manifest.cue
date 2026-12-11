// SPDX-License-Identifier: Apache-2.0

package registry

_directoryManifests?: [{
	file_format:  "definition_manifest/2.0"
	schema_url:   #SchemaURL
	description?: string
	stability?:   "stable" | "development"
	dependencies?: []
}]
if _directoryManifests != _|_ {
	publication: {
		for key, val in _directoryManifests[0]
		if key != "file_format" && key != "dependencies" {(key): val}
	}
}
