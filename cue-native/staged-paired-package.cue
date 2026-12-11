// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

// Read an exact named base metric and span from a witnessed authored diamond. Paths
// in legacy authoring are inert metadata, never used to discover providers.
#StagedPairAuthorEdge: {
	schema_url!:    #DependencyGraphURL
	name?:          string & !=""
	registry_path?: string & !=""
}
#StagedPairAuthoring: {
	schema_url!: #DependencyGraphURL
	dependencies!: [#StagedPairAuthorEdge, #StagedPairAuthorEdge]
	description?: string
	stability?:   "stable" | "development"
} & ({file_format!: "definition_manifest/2.0"} | {file_format?: _|_, name!: string & !=""})
_stagedPairRootManifest: [#StagedPairAuthoring]
#ExactStagedPairName: string & =~"^[a-zA-Z0-9_]+([.][a-zA-Z0-9_]+)+$"
#StagedPairDefinition: {
	file_format!: "definition/2"
	imports!: {
		spans!: [#ExactStagedPairName]
		metrics!: [#ExactStagedPairName]
	}
}
_stagedPairRootDefinition: [#StagedPairDefinition]
let root = _stagedPairRootManifest[0]
let wanted = _stagedPairRootDefinition[0].imports.spans[0]

_rootManifest: [{
	file_format: "manifest/2.0"
	schema_url:  root.schema_url
	dependencies: [for dep in root.dependencies {{schema_url: dep.schema_url}}]
}]
stagedDependencySymbols: [
	{kind: "span", namespace: "base", id: wanted},
	{kind: "metric", namespace: "base", id: _stagedPairRootDefinition[0].imports.metrics[0]},
]
publication: {
	schema_url: root.schema_url
	stability:  *"development" | "stable"
	for k, v in root if k == "description" || k == "stability" {(k): v}
}
let receipt = stagedSpanOwnerReceipt
let metricRow = stagedDependencyPayload.symbols[1]
let metricBinding = metricRow.binding
let metricKey = metricBinding.symbol
let selected = metricBinding.selected_owner
#StagedPairedMetricSnapshot: {
	key: #StagedBaseKey & {kind: "metric"}
	wire: #StagedWire
	let wantedMetric = key
	let sourceWire = wire
	let rows = (#StagedWireLookup & {key: wantedMetric, document: sourceWire}).rows
	let base = (rows & [{...}])[0]
	let aliases = [for row in sourceWire.refinements.metrics if row.id == key.id {row}]
	let aliasRow = (aliases & [{id: key.id, name: key.id, ...}])[0]
	let read = #StagedReadSignal & {key: wantedMetric, row: base, document: sourceWire}
	let aliasRead = #StagedReadSignal & {
		key: wantedMetric
		row: {for k, v in aliasRow if k != "id" {(k): v}}
		document: sourceWire
	}
	if read.owner != aliasRead.owner || read.payload != aliasRead.payload ||
		read.binding_order != aliasRead.binding_order || read.wire_requirement != aliasRead.wire_requirement {
		error("staged same-ID metric refinement differs from base: \(key.id)")
	}
	result: {
		owner:                read.owner
		payload:              #ResolvedMetric & read.payload
		binding_order:        read.binding_order
		explicit_requirement: read.wire_requirement
	}
}
let metricSnapshot = (#StagedPairedMetricSnapshot & {key: metricKey, wire: _stagedPayloadPackages[selected]}).result

stagedPairPublicationChecks: {
	authoring:  _stagedPairRootManifest
	definition: _stagedPairRootDefinition
	staged:     receipt
	metric:     metricSnapshot
	if selected != receipt.binding.selected_owner || metricSnapshot.owner != selected ||
		metricSnapshot.payload != metricRow.payload {
		error("staged paired metric must match the same selected owner and canonical payload")
	}
	if metricSnapshot.binding_order != list.SortStrings(metricSnapshot.binding_order) {
		error("staged paired metric publisher cannot preserve this binding order")
	}
	if len(metricBinding.encounters) != 1 {
		error("exactly one direct branch may offer the staged metric")
	}
	for encounter in metricBinding.encounters {
		let offered = (#StagedPairedMetricSnapshot & {key: metricKey, wire: _stagedPayloadPackages[encounter.via]}).result
		let defining = (#StagedPairedMetricSnapshot & {key: metricKey, wire: _stagedPayloadPackages[encounter.original_owner]}).result
		if offered.owner != encounter.original_owner || defining != offered {
			error("staged metric refinement offer differs from defining owner: \(metricKey.id)")
		}
	}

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

_verifiedStagedPairImport: {
	graph: {for k, v in receipt.graph if k != "original_closure" {(k): v}}
	binding:              receipt.binding
	payload:              receipt.selected_span.payload
	binding_order:        receipt.selected_span.binding_order
	explicit_requirement: receipt.selected_span.explicit_requirement
	metric: {
		binding:              metricBinding
		payload:              metricSnapshot.payload
		explicit_requirement: metricSnapshot.explicit_requirement
	}

}

// The output is internal to the staging boundary. Both the full proof and the
// canonical handoff are evaluated against the same exact staged documents.
let authoredPublication = publication
stagedPairPublicationSeed: {
	proof:       stagedPairPublicationChecks
	verified:    _verifiedStagedPairImport
	publication: authoredPublication
}
