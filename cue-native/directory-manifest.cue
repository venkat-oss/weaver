@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

#DirectoryDefinitionManifest: {
	file_format?: "definition_manifest/2.0" | null
	schema_url:   #SchemaURL
	description?: string | null
	stability?:   #V2SignalStability | "experimental"
	dependencies?: []
}

// Named manifests exist in upstream fixtures although stock does not use the
// name to identify, resolve, or publish the registry. Only read-only stats
// may retain this authored label; check and package keep the strict schema.
#DirectoryStatsManifest: {
	#DirectoryDefinitionManifest...
	name?: string
}
_statsManifestSource: *false | bool
#DirectoryManifestSource: {
	if _statsManifestSource {#DirectoryStatsManifest}
	if !_statsManifestSource {#DirectoryDefinitionManifest}
}

_directoryManifests?: [#DirectoryManifestSource]

#DirectoryManifestFormat: {
	documents: [#DirectoryManifestSource]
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
