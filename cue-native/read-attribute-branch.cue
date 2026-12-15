@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"encoding/json"
	"list"
)

// A branch may declare visible definitions and use one leaf's attributes,
// but the use-site rows are not registry exports.
requested: string & !="" @tag(attribute)
branchManifest: #AttributeBranchManifest & {
	schema_url: #SchemaURL
	dependencies: [{schema_url: leafManifest.schema_url}]
}
branchWire: #AttributeBranchWire & {
	schema_url: #SchemaURL & branchManifest.schema_url & !=leafManifest.schema_url
	dependencies: [leafManifest.schema_url]
}
leafManifest: #AttributeBranchManifest & {schema_url: #SchemaURL, dependencies: []}
leafWire: #AttributeBranchWire & {
	schema_url: leafManifest.schema_url
	dependencies: []
}
#AttributeBranchManifest: {
	file_format:           "manifest/2.0"
	resolved_registry_uri: "resolved.yaml"
	...
}
#AttributeBranchWire: {
	file_format: "resolved/2.0"
	registry: {
		attributes: [...(int & >=0)] & list.UniqueItems()
		...
	}
	attribute_catalog: [...{key: string & !="", ...}]
	...
}

// Compare closed JSON data rather than the evaluator's lazy branch
// prototypes. Keep objects order-independent, lists ordered, and integer
// vs floating-point values distinct as under the original equality.
#AttributeBranchWitness: {
	input: _
	let value = input
	if (value & {...}) != _|_ {
		let keys = list.SortStrings([for k, _ in value {k}])
		result: ["object", [for k in keys {[k, (#AttributeBranchWitness & {input: value[k]}).result]}]]
	}
	if (value & [...]) != _|_ {
		result: ["array", [for item in value {(#AttributeBranchWitness & {input: item}).result}]]
	}
	if (value & number) != _|_ {
		result: ["number", (value & int) != _|_, value]
	}
	if (value & (string | bool | null)) != _|_ {
		result: ["scalar", value]
	}
}

let branchIDs = branchWire.registry.attributes
let leafIDs = leafWire.registry.attributes
let branchKeys = [for row in branchWire.attribute_catalog {row.key}] & list.UniqueItems()
let leafKeys = [for row in leafWire.attribute_catalog {row.key}] & list.UniqueItems()
let branchDefinitions = [
	for i in branchIDs {
		branchWire.attribute_catalog[i] & {provenance?: _|_}
	},
]
let leafDefinitions = [
	for i in leafIDs {
		leafWire.attribute_catalog[i] & {provenance?: _|_}
	},
]
let leafByKey = {for row in leafDefinitions {(row.key): row}}
let imported = [
	for i, row in branchWire.attribute_catalog if !list.Contains(branchIDs, i) {
		let definition = leafByKey[row.key]
		let payload = {for k, v in row if k != "provenance" {(k): v}}
		let offered = (#AttributeBranchWitness & {input: payload}).result
		let owner = (#AttributeBranchWitness & {input: definition}).result
		if json.Unmarshal(json.Marshal(offered)) == json.Unmarshal(json.Marshal(owner)) && row.provenance == {source: 0} &&
			!(#IsExcluded & {input: definition}).value {
			key: row.key
			value: {for k, v in payload if k != "key" {(k): v}}
		}
	},
]
let selected = [
	for row in branchDefinitions if row.key == requested && !(#IsExcluded & {input: row}).value {row},
] & [{#Attribute..., key: requested, type: #ConcreteAttributeType}]
let allImportsVerified = len(imported) > 0 && len(imported) == len(branchWire.attribute_catalog)-len(branchIDs)

attributeBranchProjection: {
	if allImportsVerified && len(branchKeys) == len(branchWire.attribute_catalog) &&
		len(leafKeys) == len(leafWire.attribute_catalog) {
		dependencyInputs: attributeProviders: (branchWire.schema_url): {
			schema_url:      branchWire.schema_url
			leaf_schema_url: leafWire.schema_url
			observed_leaf_attributes: {for observed in imported {(observed.key): observed.value}}
			attributes: (requested): {
				for k, v in selected[0] if k != "key" {(k): v}
			}
		}
	}
}
