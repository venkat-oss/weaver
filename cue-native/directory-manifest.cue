// SPDX-License-Identifier: Apache-2.0

package registry

#DirectoryDefinitionManifest: {
	file_format?: "definition_manifest/2.0" | null
	schema_url:   #SchemaURL
	description?: string | null
	stability?:   #V2SignalStability | "experimental"
	dependencies?: []
}
_directoryManifests?: [#DirectoryDefinitionManifest]

#DirectoryManifestFormat: {
	documents: [#DirectoryDefinitionManifest]
	// Stock treats a missing or explicit null format as legacy, not an empty string.
	needs_format_warning: len([for key, val in documents[0]
		if key == "file_format" && val != null {val}]) == 0
}

if _directoryManifests != _|_ {
	publication: {
		for key, val in _directoryManifests[0]
		if key == "schema_url" {(key): val}
		for key, val in _directoryManifests[0] if key == "description" && val != null {description: val}

		// Preserve the authored legacy spelling in the raw manifest only.
		for key, val in _directoryManifests[0] if key == "stability" {
			if val == "experimental" {stability: "development"}
			if val != "experimental" {stability: val}
		}
	}
}
