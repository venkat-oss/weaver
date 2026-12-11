// SPDX-License-Identifier: Apache-2.0

package registry

// Decode as a one-element list to prevent YAML multi-document inputs from
// being combined or silently narrowed to the first document.
_directoryDefinitions: [#V2Source]
source: _directoryDefinitions[0]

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
