@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

#AttributeOnlyPackage: {
	manifest: {
		file_format:           "manifest/2.0"
		schema_url:            #SchemaURL
		resolved_registry_uri: "resolved.yaml"
		dependencies:          []
		...
	}
	resolved: {
		file_format:  "resolved/2.0"
		schema_url:   manifest.schema_url
		dependencies: []
		registry: {
			attributes:       [...(int & >=0)] & list.UniqueItems()
			attribute_groups: []
			metrics:          []
			spans:            []
			events:           []
			entities:         []
			...
		}
		refinements:       {metrics: [], spans: [], events: [], entities: []}
		attribute_catalog: [...{key: string & !="", ...}]
		...
	}
	#ExportedRow: {
		#Attribute...
		type: #ConcreteAttributeType
		key:  string & !=""
	}
	let Rows = [for i in resolved.registry.attributes {
		close(resolved.attribute_catalog[i] & #ExportedRow)...
	}]
	snapshot: #UpgradePackage & {
		schema_url: manifest.schema_url
		attributes: {
			let keys = [for row in Rows {
				row.key...
			}] & list.UniqueItems()
			for i, k in keys {
				let row = Rows[i]
				(k): {
					visible: *true | bool
					visible: !(#IsExcluded & {
						input: row...
					}).value
					definition: {
						for field, annotations in row if field == "annotations"
						for namespace, _ in annotations if namespace == "privacy_sensitivity" {
							error("attribute upgrade witness does not support privacy_sensitivity")
						}
						for field, value in row if !list.Contains(["key", "annotations"], field) {
							(field): value...
						}
						for field, annotations in row if field == "annotations"
						// Dependency exclusion is recorded separately as visibility;
						// generation annotations remain part of the definition.
						for namespace, annotation in annotations
						if namespace == "value" || namespace == "code_generation" {
							annotations: {
								(namespace): annotation...
							}
						}
					}
				}
			}
		}
	}
}
original_manifest: _
original_resolved: _
selected_manifest: _
selected_resolved: _

let originalPackage = #AttributeOnlyPackage & {manifest: original_manifest, resolved: original_resolved}
let selectedPackage = #AttributeOnlyPackage & {manifest: selected_manifest, resolved: selected_resolved}

// Force package shape and manifest/wire identity checks independently
// of the projected fields, which may not otherwise depend on them.
attributeUpgradePackageChecks: [
	for snapshot in [originalPackage, selectedPackage] {
		{manifest: snapshot.manifest, resolved: snapshot.resolved}
	},
]
upgradeKey: *"attributeUpgrade" | "groupAttributeUpgrade" | "eventParentUpgrade" @tag(upgrade_key)
attributeUpgradeProjection: dependencyInputs: (upgradeKey): {
	original: originalPackage.snapshot
	selected: selectedPackage.snapshot
}

// A published parent can be used without the original canonical member
// schema. Do not manufacture an original package to fill that gap.
selectedAttributePackageChecks: {manifest: selectedPackage.manifest, resolved: selectedPackage.resolved}
selectedEventParentUpgradeProjection: dependencyInputs: eventParentUpgrade: selected: selectedPackage.snapshot
