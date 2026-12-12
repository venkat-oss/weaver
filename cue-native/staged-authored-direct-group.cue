@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

// A bounded authored source, consumed as data. Other signal families and
// selector forms stay with their existing explicitly qualified workflows.
#StagedAuthoredDirectGroupDefinition: {
	file_format: "definition/2"
	imports: attribute_groups!: [#StagedGroupID]
	attributes?: [...#SourceAttribute]
	attribute_groups?: [...#SourceAttributeGroup]
}
stagedAuthoredDirectGroup: #StagedAuthoredDirectGroupDefinition
let authored = stagedAuthoredDirectGroup
stagedGroupImportDefinition: {
	file_format: authored.file_format
	imports:     authored.imports
}

// Bind one existing exact group offer to the ordinary local authored
// registry projection. Keep all local data subject to #V2Source in the
// normal publisher. No provenance from the source enters the proof lane.
stagedAuthoredDirectGroupSeed: {
	stagedPublicGroupSeed
	local_source: #V2Source & {
		file_format: authored.file_format
		for field, value in authored if field == "attributes" || field == "attribute_groups" {
			(field): value
		}
	}
}
