@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

// Only exact local import-only definitions and one explicit two-hop chain
// qualify. Legacy paths are source metadata, never a discovery input.
#StagedAuthoredDependency: {
	schema_url!:    #DependencyGraphURL
	name?:          string & !=""
	registry_path?: string & !=""
}
#StagedAuthoredManifest: {
	schema_url!: #DependencyGraphURL
	dependencies!: [#StagedAuthoredDependency]
	description?: string
	stability?:   "stable" | "development"
} & ({
	file_format!: "definition_manifest/2.0"
} | {
	file_format?: _|_
	name!:        string & !=""
})
_stagedRootManifest: [#StagedAuthoredManifest]
#StagedAuthoredDefinition: {
	file_format!: "definition/2"
	imports!: metrics!: [string & =~"^[a-zA-Z0-9_]+([.][a-zA-Z0-9_]+)+$"]
}
_stagedRootDefinition: [#StagedAuthoredDefinition]

let rootAuthoring = _stagedRootManifest[0]
let metricName = _stagedRootDefinition[0].imports.metrics[0]
_rootManifest: [{
	file_format: "manifest/2.0"
	schema_url:  rootAuthoring.schema_url
	dependencies: [for dep in rootAuthoring.dependencies {{schema_url: dep.schema_url}}]
}]
stagedDependencySymbols: [{kind: "metric", namespace: "base", id: metricName}]
publication: {
	schema_url: rootAuthoring.schema_url
	stability:  *"development" | "stable"
	for key, value in rootAuthoring if key == "stability" || key == "description" {(key): value}
}

let result = stagedDependencyPayload
let chosenMetric = result.symbols[0]
let binding = chosenMetric.binding
let picked = binding.selected_owner
let directOwner = rootAuthoring.dependencies[0].schema_url
let selectedWire = stagedDependencyWire[picked]
let selectedRow = ((#StagedWireLookup & {key: binding.symbol, document: selectedWire}).rows & [{...}])[0]
let readback = #StagedReadSignal & {key: binding.symbol, row: selectedRow, document: selectedWire}

// Materialize these separately from the companion so a fixed projection
// cannot skip otherwise unused scope guards.
stagedMetricPublicationChecks: {
	root_manifest:   _stagedRootManifest
	root_definition: _stagedRootDefinition
	direct: [directOwner] & result.graph.direct
	chain: list.SortStrings([picked, directOwner]) & result.graph.closure
	authored: {
		(rootAuthoring.schema_url): [directOwner]
		(directOwner): [picked]
		(picked): []
	} & result.graph.observed
	original: [{via: directOwner, original_owner: picked}] & binding.encounters
	nonlocal: picked & !=directOwner
	if readback.binding_order != list.SortStrings(readback.binding_order) {
		error("staged metric publication cannot preserve this binding order")
	}
}
// Adapt proved values to the existing canonical import type. In particular,
// do not copy the resolved default as an explicit authored requirement.
let metricImport = {name: metricName, schema_url: directOwner, leaf_schema_url: picked}
let metricProvider = {
	name:              metricName
	schema_url:        directOwner
	leaf_schema_url:   picked
	origin_schema_url: picked
	leaf_observed:     true
	metric: {
		for k, v in chosenMetric.payload if k != "name" && k != "provenance" && k != "requirement_level" {(k): v}
		readback.wire_requirement
	}
}

// As with staged span and paired publication, carry the full authored proof
// and the concrete canonical input together. This is not a second registry.
let authoredPublication = publication
stagedPublicationSeed: {
	proof:       stagedMetricPublicationChecks
	publication: authoredPublication
	verified: {
		metric_import:   metricImport
		metric_provider: metricProvider
	}
}
