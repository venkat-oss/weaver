@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

#StagedReexportGroupRow: {
	#StagedPublicGroupHeader...
	provenance: #StagedProvenance
	attributes: [...#StagedGroupPhysicalUse]
}

#StagedReexportGroupMember: {
	#ResolvedAttributeDefinition...
	key:        string & !=""
	provenance: #StagedProvenance
}

#ReadStagedPublicGroupReexport: {
	key:       #StagedPublicGroupKey
	encounter: #DependencySymbolEncounter
	graph:     #SelectedDependencyGraph
	document:  #StagedWire
	let identity = key
	let witness = encounter
	let carrierWire = document
	let exactOrigin = witness.original_owner
	let exactVia = witness.via
	let matches = [for row in carrierWire.registry.attribute_groups if row.id == identity.id {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		row...
	}]
	let wireDeps = list.Concat([for field, deps in carrierWire if field == "dependencies" {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		deps...
	}])
	result: {
		if exactOrigin == exactVia || carrierWire.schema_url != exactVia ||
			!list.Contains(graph.direct, exactVia) || graph.observed[exactVia] != [exactOrigin] ||
			graph.observed[exactOrigin] != [] {
			error("staged group re-export requires an independently witnessed exact carrier-to-leaf edge")
		}
		if len(matches) != 1 {error("staged carrier has no unique public group row: \(identity.id)")}
		if len(matches) == 1 {
			let group = matches[0] & #StagedReexportGroupRow
			if (#IsExcluded & {input: group...}).value {
				error("staged group re-export is excluded: \(identity.id)")
			}
			if [for i, url in wireDeps if i == group.provenance.source {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				url...
			}] != [exactOrigin] {
				error("staged carrier group provenance does not name its exact origin: \(identity.id)")
			}

			symbol: identity...
			defining_owner: exactOrigin...
			header: (#StagedPublicGroupHeader & {
				for field, value in group if field != "attributes" && field != "provenance" {
					(field): value...
				}
			})...
			members: [
				for use in group.attributes {
					let physical = carrierWire.attribute_catalog[use.base]
					if len([for field, value in physical if field == "provenance" {
						// TODO(cue-fix): under the old semantics the embedding below closed the
						// enclosing struct when the comprehension fired; it no longer does.
						value...
					}]) != 1 {
						error("staged carrier member requires explicit wire provenance: \(physical.key)")
					}
					let member = physical & #StagedReexportGroupMember
					if [for i, url in wireDeps if i == member.provenance.source {
						// TODO(cue-fix): under the old semantics the embedding below closed the
						// enclosing struct when the comprehension fired; it no longer does.
						url...
					}] != [exactOrigin] {
						error("staged carrier member provenance does not name its exact origin: \(member.key)")
					}

					key: member.key...
					payload: (#ResolvedAttributeUse & {
						for field, value in member if field != "key" && field != "provenance" {
							(field): value...
						}
						provenance: {
							source: exactOrigin...
						}
						requirement_level: use.requirement_level...
					})...
				},
			]
			binding_order: [for member in members {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				member.key...
			}] & list.UniqueItems()
		}
	}
}

let reexportRoot = stagedGroupRootAuthority
let reexportPins = [for pin in reexportRoot.dependencies {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	pin.schema_url...
}]
let reexportID = stagedGroupImportDefinition.imports.attribute_groups[0]
let reexportKey = #StagedPublicGroupKey & {id: reexportID}
let witnessedGraph = stagedDependencyGraph
let reexportGraph = {for field, value in witnessedGraph if field != "original_closure" {
	(field): value...
}}
let offerStates = {
	for provider in witnessedGraph.direct {
		(provider): {
			let packet = _stagedPayloadPackages[provider]
			let candidates = [for row in packet.registry.attribute_groups if row.id == reexportID {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				row...
			}]
			if len(candidates) == 0 {eligible: false}
			if len(candidates) > 1 {
				eligible: error("staged group carrier has duplicate offers: \(reexportID)")
			}
			if len(candidates) == 1 {
				eligible: !(#IsExcluded & {
					input: candidates[0]...
				}).value
				if eligible {
					let row = candidates[0] & #StagedReexportGroupRow
					let deps = list.Concat([for field, urls in packet if field == "dependencies" {
						// TODO(cue-fix): under the old semantics the embedding below closed the
						// enclosing struct when the comprehension fired; it no longer does.
						urls...
					}])
					let origins = [for i, url in deps if i == row.provenance.source {
						// TODO(cue-fix): under the old semantics the embedding below closed the
						// enclosing struct when the comprehension fired; it no longer does.
						url...
					}]
					if len(origins) != 1 {origin: error("staged carrier group requires explicit exact wire provenance")}
					if len(origins) == 1 {
						origin: origins[0]...
					}
				}
			}
		}
	}
}
let reexportOffers = [
	for provider in witnessedGraph.direct if offerStates[provider].eligible {
		via:            provider
		original_owner: offerStates[provider].origin
	},
]

// This proof is not a publication seed or a trusted host entry point.
// The existing direct-only group admission is unchanged.
stagedPublicGroupReexportProof: {
	if witnessedGraph.root_schema_url != reexportRoot.schema_url || witnessedGraph.direct != reexportPins {
		error("staged re-export root does not match declared manifest identity and order")
	}
	if len(reexportOffers) != 1 {
		error("staged public group requires one eligible exact re-export offer: \(reexportID)")
	}
	if len(reexportOffers) == 1 {
		let offer = reexportOffers[0] & #DependencySymbolEncounter
		let bound = (#BindDependencySymbol & {
			graph: reexportGraph
			key:   reexportKey...
			input: [offer]
		}).binding
		let original = offer.original_owner
		let selectedLeaf = (#ReadStagedPublicGroup & {
			key: reexportKey...
			owner: original...
			document: _stagedPayloadPackages[original]...
		}).result
		let carrier = (#ReadStagedPublicGroupReexport & {
			key:       reexportKey...
			encounter: offer...
			graph:     reexportGraph
			document: _stagedPayloadPackages[offer.via]...
		}).result
		if bound.selected_owner != original {
			error("staged group re-export cannot fall back to its unselected original owner")
		}
		if carrier != selectedLeaf {
			error("staged group carrier payload or member order differs from exact origin: \(reexportID)")
		}

		binding: bound...
		snapshot: selectedLeaf...
		graph:    reexportGraph
	}
}
