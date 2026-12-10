// SPDX-License-Identifier: Apache-2.0
package registry

import (
	"encoding/json"
	"list"
)

// This reader binds local associations against exported identity only. It
// accepts one published package without dependencies, never source discovery.
associationManifest: _
associationResolved: _
let manifestOwners = [for k, v in associationManifest if k == "schema_url" {v}]
let wireOwners = [for k, v in associationResolved if k == "schema_url" {v}]
let localEntityIDs = [for entity in associationResolved.registry.entities {entity.type}] & list.UniqueItems()
associationProviderChecks: {
	manifest: associationManifest & {
		file_format:           "manifest/2.0"
		schema_url:            #SchemaURL
		resolved_registry_uri: "resolved.yaml"
		dependencies?: []
		...
	}
	resolved: associationResolved & {
		file_format: "resolved/2.0"
		schema_url:  manifest.schema_url
		dependencies?: []
		registry: {entities: [{type: string, identity: [int & >=0, ...(int & >=0)], ...},
			...{type: string, identity: [int & >=0, ...(int & >=0)], ...}], ...
		}
		...
	}
	owners: [manifest.schema_url] & manifestOwners & wireOwners
	entityIDs: localEntityIDs
	visibility: [
		for entity in resolved.registry.entities {
			0 & len([for k, _ in entity if k == "provenance" {k}])
			0 & len([for k, v in entity if k == "annotations" if v.dependency_resolution.exclude == true {1}])
		},
	]
}
associationProviderReadback: dependencyInputs: associationProvider: #AssociationProvider & {
	schema_url: associationProviderChecks.manifest.schema_url
	let wire = associationProviderChecks.resolved
	entities: {
		for entity in wire.registry.entities let id = entity.type {
			(id): {
				type: id
				identity: [
					for index in entity.identity {
						json.Unmarshal(json.Marshal(associationResolved.attribute_catalog[index])) & #ResolvedIdentityComponent
					},
				]
			}
		}
	}
}
