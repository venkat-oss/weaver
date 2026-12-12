@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

// Read one span coalesced from two unequal authored routes. Paths
// in legacy authoring are inert metadata, never used to discover providers.
#StagedSharedAuthorEdge: {
	schema_url!:    #DependencyGraphURL
	name?:          string & !=""
	registry_path?: string & !=""
}
#StagedSharedAuthoring: {
	schema_url!: #DependencyGraphURL
	dependencies!: [#StagedSharedAuthorEdge, #StagedSharedAuthorEdge]
	description?: string
	stability?:   "stable" | "development"
} & ({file_format!: "definition_manifest/2.0"} | {file_format?: _|_, name!: string & !=""})
_stagedSharedRootManifest: [#StagedSharedAuthoring]
#StagedSharedDefinition: {
	file_format!: "definition/2"
	imports!: spans!: [string & =~"^[a-zA-Z0-9_]+([.][a-zA-Z0-9_]+)+$"]
}
_stagedSharedRootDefinition: [#StagedSharedDefinition]
let root = _stagedSharedRootManifest[0]
let wanted = _stagedSharedRootDefinition[0].imports.spans[0]

_rootManifest: [{
	file_format: "manifest/2.0"
	schema_url:  root.schema_url
	dependencies: [for dep in root.dependencies {{schema_url: dep.schema_url}}]
}]
stagedDependencySymbols: [{kind: "span", namespace: "base", id: wanted}]
publication: {
	schema_url: root.schema_url
	stability:  *"development" | "stable"
	for k, v in root if k == "description" || k == "stability" {(k): v}
}
let receipt = stagedSpanOwnerReceipt

stagedSharedPublicationChecks: {
	authoring:  _stagedSharedRootManifest
	definition: _stagedSharedRootDefinition
	staged:     receipt
	// One direct branch points at the owner; the other has exactly one
	// additional relay. The two direct re-exports must each be observed.
	let leaf = receipt.binding.selected_owner
	let branches = receipt.graph.direct
	let nextHops = [for branch in branches {(receipt.graph.observed[branch] & [#DependencyGraphURL])[0]}]
	let short = [for i, next in nextHops if next == leaf {branches[i]}]
	let long = [for i, next in nextHops if next != leaf {{branch: branches[i], bridge: next}}]
	let extra = (long & [{bridge: #DependencyGraphURL, ...}])[0]
	if len(short) != 1 || receipt.graph.observed[extra.bridge] != [leaf] ||
		len(receipt.graph.observed[leaf]) != 0 ||
		len(receipt.graph.original_closure) != 4 || len(receipt.graph.closure) != 4 {
		error("expected two unequal routes to the same exact defining span owner")
	}
	if len(receipt.binding.encounters) != 2 {
		error("shared span publication requires two exact span re-exports")
	}
	if len(receipt.binding.encounters) == 2 {
		encounters: [for branch in branches {{via: branch, original_owner: leaf}}] & receipt.binding.encounters
	}
}

_verifiedStagedSpanImport: {
	graph: {for k, v in receipt.graph if k != "original_closure" {(k): v}}
	binding:              receipt.binding
	payload:              receipt.selected_span.payload
	binding_order:        receipt.selected_span.binding_order
	explicit_requirement: receipt.selected_span.explicit_requirement
}

// The output is internal to the staging boundary. Both the full proof and the
// canonical handoff are evaluated against the same exact staged documents.
let authoredPublication = publication
stagedSharedPublicationSeed: {
	proof:       stagedSharedPublicationChecks
	verified:    _verifiedStagedSpanImport
	publication: authoredPublication
}
