@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

#StagedGroupID:        string & =~"^[a-zA-Z0-9_]+([.][a-zA-Z0-9_]+)+$"
#StagedPublicGroupKey: #DependencySymbolKey & {kind: "attribute_group", namespace: "base", id: #StagedGroupID}
#StagedPublicGroupHeader: {
	#PublicAttributeGroupMetadata...
	id: string & !=""
}
#StagedGroupPhysicalUse: {
	base:              int & >=0
	requirement_level: #Requirement
}

#StagedLocalGroupRow: {
	#StagedPublicGroupHeader...
	attributes: [...#StagedGroupPhysicalUse]
}

#ReadStagedPublicGroup: {
	key:      #StagedPublicGroupKey
	owner:    #DependencyGraphURL
	document: #StagedWire
	let packet = document
	let exactOwner = owner
	let identity = key
	let rows = [for group in packet.registry.attribute_groups if group.id == identity.id {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		group...
	}]
	result: {
		if packet.schema_url != exactOwner {
			error("staged group package was not independently read for its exact owner")
		}
		if len(list.Concat([for field, urls in packet if field == "dependencies" {
			// TODO(cue-fix): under the old semantics the embedding below closed the
			// enclosing struct when the comprehension fired; it no longer does.
			urls...
		}])) != 0 {
			error("public group snapshot requires a closed published leaf")
		}
		if len(rows) != 1 {error("staged public group has no unique published row: \(identity.id)")}
		if len(rows) == 1 {
			let group = rows[0] & #StagedLocalGroupRow
			if (#IsExcluded & {input: group...}).value {
				error("staged public group is excluded: \(identity.id)")
			}

			symbol: identity...
			defining_owner: exactOwner...
			header: (#StagedPublicGroupHeader & {for k, v in group if k != "attributes" {
				(k): v...
			}})...
			// Preserve declared member order; do not sort by ID or physical source index.
			members: [
				for use in group.attributes {
					let row = packet.attribute_catalog[use.base]
					if !list.Contains(packet.registry.attributes, use.base) {
						error("staged group member is not publicly witnessed by the exact defining owner: \(row.key)")
					}
					if row.provenance != _|_ {
						error("closed published group member claims an external owner: \(row.key)")
					}

					key: row.key...
					payload: (#ResolvedAttributeUse & {
						for k, v in row if k != "key" && k != "provenance" {
							(k): v...
						}
						provenance: {
							source: exactOwner...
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

#StagedGroupRootAuthority: {
	file_format?: "definition_manifest/2.0"
	schema_url:   #DependencyGraphURL
	description?: string
	stability?:   #V2SignalStability
	dependencies: [{schema_url: #DependencyGraphURL, registry_path?: string}, ...{schema_url: #DependencyGraphURL, registry_path?: string}]
}
#StagedGroupImportDefinition: {
	file_format: "definition/2"
	imports: attribute_groups: [#StagedGroupID]
}

stagedGroupRootAuthority:    #StagedGroupRootAuthority
stagedGroupImportDefinition: #StagedGroupImportDefinition

let authoredRoot = stagedGroupRootAuthority
let declared = [for dep in authoredRoot.dependencies {
	// TODO(cue-fix): under the old semantics the embedding below closed the
	// enclosing struct when the comprehension fired; it no longer does.
	dep.schema_url...
}]
let authoredID = stagedGroupImportDefinition.imports.attribute_groups[0]
let groupKey = #StagedPublicGroupKey & {id: authoredID}
let proved = stagedDependencyGraph
let selectedGraph = {for field, value in proved if field != "original_closure" {
	(field): value...
}}
let directOffers = {
	for via in proved.direct {
		(via): {
			let packet = _stagedPayloadPackages[via]
			let matching = [for group in packet.registry.attribute_groups if group.id == authoredID {
				// TODO(cue-fix): under the old semantics the embedding below closed the
				// enclosing struct when the comprehension fired; it no longer does.
				group...
			}]
			if len(matching) == 0 {eligible: false}
			if len(matching) > 1 {
				eligible: error("staged group offer has multiple matching published rows: \(authoredID)")
			}
			if len(matching) == 1 {
				eligible: !(#IsExcluded & {
					input: matching[0]...
				}).value
			}
		}
	}
}

// Only the already checked artifact reader supplies the fact table.
// A closed direct admission separates lookup from a witnessed exact
// owner. No locator in the authored root is asked to load a package.
#StagedClosedDirectOffer: {
	graph: #SelectedDependencyGraph
	key:   #DependencySymbolKey
	eligible_by_direct: [#DependencyGraphURL]: bool
	let lookup = key
	let observed = graph
	let directIDs = list.SortStrings(observed.direct)
	let offeredIDs = list.SortStrings([for url, _ in eligible_by_direct {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		url...
	}])
	let candidates = [for url in observed.direct if eligible_by_direct[url] {
		// TODO(cue-fix): under the old semantics the embedding below closed the
		// enclosing struct when the comprehension fired; it no longer does.
		url...
	}]
	result: {
		if directIDs != offeredIDs {
			error("staged direct offer facts must cover every exact declared pin")
		}
		if len(candidates) != 1 {
			error("staged symbol requires one eligible exact direct offer: \(lookup.id)")
		}
		if len(candidates) == 1 {
			let provider = candidates[0]
			let checked = (#BindDependencySymbol & {
				graph: observed...
				key: lookup...
				input: [{
					via: provider...
					original_owner: provider...
				}]
			}).binding
			if checked.selected_owner != provider {
				error("staged direct offer cannot fall back to a non-selected owner")
			}
			if observed.observed[provider] != [] {
				error("staged direct offer requires witnessed closed provider headers")
			}

			binding: checked...
		}
	}
}

stagedPublicGroupProof: {
	if proved.root_schema_url != authoredRoot.schema_url || proved.direct != declared {
		error("staged group root does not match declared manifest identity and order")
	}
	let plan = #StagedClosedDirectOffer & {
		graph: selectedGraph
		key:   groupKey
		eligible_by_direct: {for url, fact in directOffers {
			(url): fact.eligible...
		}}
	}
	binding: plan.result.binding
	let selectedOwner = plan.result.binding.selected_owner
	snapshot: (#ReadStagedPublicGroup & {
		key:      groupKey
		owner:    selectedOwner
		document: _stagedPayloadPackages[selectedOwner]
	}).result
	graph: selectedGraph
}

// Internal typed seed only. Export as concrete data before letting the
// usual publisher unify with the canonical resolved group model.
stagedPublicGroupSeed: {
	let snapshot = stagedPublicGroupProof.snapshot
	verified: #VerifiedStagedPublicGroupImport & {
		admission: "direct"
		graph:     stagedPublicGroupProof.graph
		binding:   stagedPublicGroupProof.binding
		// NOTE(cue-fix): the __reclose wrapper below may not be needed: it only closes
		// the struct if one of the spread values in it is a closed struct.
		payload: __reclose({
			snapshot.header...
			provenance: source: snapshot.defining_owner
			binding_order: snapshot.binding_order
			attributes: {for member in snapshot.members {
				(member.key): member.payload...
			}}
		})
	}
	publication: {
		schema_url: authoredRoot.schema_url
		stability:  *"development" | #V2SignalStability
		for field, val in authoredRoot if field == "description" || field == "stability" {
			(field): val...
		}
	}
}
