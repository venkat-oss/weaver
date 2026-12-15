@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

// A private carrier verifier over the same independently frozen
// artifacts as the closed direct lane. Never attach both host contracts.
_stagedArtifactPurpose:     "public_group"
_stagedSelectorsManifest:   [#StagedGroupRootAuthority & {dependencies: [{...}]}]
_stagedSelectorsDefinition: [#StagedAuthoredDirectGroupDefinition]
stagedGroupRootAuthority:   _stagedSelectorsManifest[0]
stagedAuthoredDirectGroup:  _stagedSelectorsDefinition[0]
_cliProviders:              [{...}, {...}]

_rootManifest: [{
	file_format:  "manifest/2.0"
	schema_url:   stagedGroupRootAuthority.schema_url
	dependencies: [for pin in stagedGroupRootAuthority.dependencies {{schema_url: pin.schema_url}}]
}]

stagedAuthoredReexportGroupSeed: {
	let proof = stagedPublicGroupReexportProof
	let group = proof.snapshot
	verified: #VerifiedStagedPublicGroupImport & {
		admission: "exact_carrier"
		graph:     proof.graph
		binding:   proof.binding
		// NOTE(cue-fix): the __reclose wrapper below may not be needed: it only closes
		// the struct if one of the spread values in it is a closed struct.
		payload: __reclose({
			group.header...
			provenance: source: group.defining_owner
			binding_order: group.binding_order
			attributes: {for member in group.members {
				(member.key): member.payload...
			}}
		})
	}
	publication: {
		schema_url: stagedGroupRootAuthority.schema_url
		stability:  *"development" | #V2SignalStability
		for field, value in stagedGroupRootAuthority if field == "description" || field == "stability" {
			(field): value...
		}
	}
	local_source: #V2Source & {
		let authored = stagedAuthoredDirectGroup
		file_format: authored.file_format
		for field, value in authored if field == "attributes" || field == "attribute_groups" {
			(field): value...
		}
	}
}
