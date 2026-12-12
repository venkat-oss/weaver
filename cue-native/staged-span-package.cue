@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

// Read one exact named base span from a witnessed authored diamond. Paths
// in legacy authoring are inert metadata, never used to discover providers.
#StagedSpanAuthorEdge: {
	schema_url!:    #DependencyGraphURL
	name?:          string & !=""
	registry_path?: string & !=""
}
#StagedSpanAuthoring: {
	schema_url!: #DependencyGraphURL
	dependencies!: [#StagedSpanAuthorEdge, #StagedSpanAuthorEdge]
	description?: string
	stability?:   "stable" | "development"
} & ({file_format!: "definition_manifest/2.0"} | {file_format?: _|_, name!: string & !=""})
_stagedSpanRootManifest: [#StagedSpanAuthoring]
#StagedSpanAuthoredDefinition: {
	file_format!: "definition/2"
	imports!: spans!: [string & =~"^[a-zA-Z0-9_]+([.][a-zA-Z0-9_]+)+$"]
}
_stagedSpanRootDefinition: [#StagedSpanAuthoredDefinition]
let root = _stagedSpanRootManifest[0]
let wanted = _stagedSpanRootDefinition[0].imports.spans[0]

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

stagedSpanPublicationChecks: {
	authoring:  _stagedSpanRootManifest
	definition: _stagedSpanRootDefinition
	staged:     receipt
	// Exactly two exposing branches with independent same-family leaf
	// versions. The current winner is selected by the existing kernel.
	let branches = receipt.graph.observed[root.schema_url]
	let left = (receipt.graph.observed[branches[0]] & [#DependencyGraphURL])[0]
	let right = (receipt.graph.observed[branches[1]] & [#DependencyGraphURL])[0]
	let first = #ReleaseURL & {url: left}
	let second = #ReleaseURL & {url: right}
	if left == right || first.family != second.family ||
		len(receipt.graph.observed[left]) != 0 || len(receipt.graph.observed[right]) != 0 ||
		len(receipt.graph.original_closure) != 4 || len(receipt.graph.closure) != 3 {
		error("expected two authored diamond branches with distinct compatible leaf versions")
	}
	if receipt.binding.selected_owner != left && receipt.binding.selected_owner != right {
		error("selected span owner must be an independently provided diamond leaf")
	}
	if len(receipt.binding.encounters) != 1 {
		error("exactly one direct branch may offer the staged span")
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
stagedPublicationSeed: {
	proof:       stagedSpanPublicationChecks
	verified:    _verifiedStagedSpanImport
	publication: authoredPublication
}
