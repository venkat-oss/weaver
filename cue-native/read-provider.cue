@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

requested:    string & !=""       @tag(attribute)
providerMode: *"single" | "multi" @tag(provider_mode)
providerManifest: {
	file_format:           "manifest/2.0"
	schema_url:            #SchemaURL
	resolved_registry_uri: "resolved.yaml"
	dependencies: []
	...
}
providerResolved: {
	file_format: "resolved/2.0"
	schema_url:  providerManifest.schema_url
	dependencies: []
	registry: {
		attributes: [...(int & >=0)] & list.UniqueItems()
		...
	}
	attribute_catalog: [...{key: string, ...}]
	...
}

// A catalog also contains use-site-only rows; only registry.attributes
// exports definitions. Demand exactly one declared definition for this key.
_exportedDefinitions: [for i in providerResolved.registry.attributes {providerResolved.attribute_catalog[i]}]
_selected: [for row in _exportedDefinitions if row.key == requested && !(#IsExcluded & {input: row}).value {row}]
_selected: [{#Attribute..., key: requested, type: #ConcreteAttributeType, provenance?: _|_}]

let provider = {
	schema_url: providerManifest.schema_url
	attributes: (requested): {
		// Package/catalog field order is not protocol data. Emit the
		// companion data in one stable order for both stock and CUE wires.
		for k in list.SortStrings([for key, _ in _selected[0] if key != "key" {key}]) {
			(k): _selected[0][k]
		}
	}
}
providerProjection: {
	if providerMode == "single" {dependencyInputs: attributeProvider: provider}
	if providerMode == "multi" {dependencyInputs: attributeProviders: (providerManifest.schema_url): provider}
}
