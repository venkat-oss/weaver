// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"list"
	"strings"
)

#StagedSelectorsManifest: {
	schema_url!: #DependencyGraphURL
	dependencies!: [{
		schema_url!:    #DependencyGraphURL
		registry_path?: string & !=""
	}, {
		schema_url!:    #DependencyGraphURL
		registry_path?: string & !=""
	}]
	description?: string
	stability?:   "stable" | "development"
} & ({file_format!: "definition_manifest/2.0"} | {file_format?: _|_, name!: string & !=""})

#SelectorExactID: string & =~"^[a-zA-Z0-9_]+([.][a-zA-Z0-9_]+)+$"
#SelectorPattern: #SelectorExactID | (string & =~"^[a-zA-Z0-9_]+([.][a-zA-Z0-9_]+)*[.][*]$")
#StagedSelectorsDefinition: {
	file_format!: "definition/2"
	imports!: {
		metrics!: [#SelectorPattern, ...#SelectorPattern] & list.MaxItems(16)
		spans!: [#SelectorPattern, ...#SelectorPattern] & list.MaxItems(16)
	}
}
_stagedSelectorsDefinition: [#StagedSelectorsDefinition]
_stagedSelectorsManifest: [#StagedSelectorsManifest]
let authored = _stagedSelectorsManifest[0]
let authoredImports = _stagedSelectorsDefinition[0].imports
_rootManifest: [{
	file_format: "manifest/2.0"
	schema_url:  authored.schema_url
	dependencies: [for entry in authored.dependencies {{schema_url: entry.schema_url}}]
}]
publication: {
	schema_url: authored.schema_url
	stability:  *"development" | "stable"
	for k, v in authored if k == "description" || k == "stability" {(k): v}
}

#ScopedStagedSelector: {
	names: [...#SelectorExactID]
	pattern: #SelectorPattern
	let query = pattern
	if strings.HasSuffix(query, ".*") {
		matched: [for name in names if strings.HasPrefix(name, strings.TrimSuffix(query, "*")) {name}]
	}
	if !strings.HasSuffix(query, ".*") {
		matched: [for name in names if name == query {name}]
	}
}

// Filter the import visibility first, like stock V2. A hidden exact name
// leaves its authored selector occurrence unmatched; it is not exported.
let metricCandidates = list.SortStrings([for n, _ in {
	for _, wire in stagedDependencyWire for row in wire.registry.metrics
	if !(#IsExcluded & {input: row}).value {(row.name): true}
} {n}])
let spanCandidates = list.SortStrings([for n, _ in {
	for _, wire in stagedDependencyWire for row in wire.registry.spans
	if !(#IsExcluded & {input: row}).value {(row.type): true}
} {n}])
let metricMatches = [for p in authoredImports.metrics {(#ScopedStagedSelector & {names: metricCandidates, pattern: p}).matched}]
let spanMatches = [for p in authoredImports.spans {(#ScopedStagedSelector & {names: spanCandidates, pattern: p}).matched}]
let metricIDs = list.SortStrings([for name, _ in {for match in metricMatches for n in match {(n): true}} {name}])
let spanIDs = list.SortStrings([for name, _ in {for match in spanMatches for n in match {(n): true}} {name}])
let selectorKeys = list.Concat([
	[for metricID in metricIDs {{kind: "metric", namespace: "base", id: metricID}}],
	[for spanID in spanIDs {{kind: "span", namespace: "base", id: spanID}}],
])
stagedDependencySymbols: selectorKeys

let staged = stagedDependencyPayload
let chosenRows = [for item in staged.symbols {
	let bind = item.binding
	let owner = bind.selected_owner
	let checked = (#StagedBaseSnapshot & {key: bind.symbol, document: _stagedPayloadPackages[owner]}).result

	// Snapshot equality already includes annotations and therefore proves
	// that the validated base and its same-ID alias share visibility.
	if (#IsExcluded & {input: checked.payload}).value {
		error("selected staged symbol or alias is excluded: \(bind.symbol.id)")
	}
	if checked.owner != owner || checked.payload != item.payload ||
		bind.encounters != [{via: owner, original_owner: owner}] {
		error("selector output requires an independently selected direct exact leaf: \(bind.symbol.id)")
	}
	if bind.symbol.kind == "metric" && list.SortStrings(checked.binding_order) != checked.binding_order {
		error("staged metric publisher cannot preserve this binding order")
	}
	kind:                 bind.symbol.kind
	id:                   bind.symbol.id
	binding:              bind
	payload:              checked.payload
	binding_order:        checked.binding_order
	explicit_requirement: checked.explicit_requirement
}]
let authoredPublication = publication
stagedBaseSelectorSeed: {
	proof: {
		root_manifest:   _stagedSelectorsManifest
		root_definition: _stagedSelectorsDefinition
		if list.SortStrings(_cliOwnerURLs) != list.SortStrings([for pin in authored.dependencies {pin.schema_url}]) {
			error("staged base selectors require the exact authored provider set")
		}

		if staged.graph.closure != list.SortStrings(staged.graph.direct) || len(staged.graph.original_closure) != 2 {
			error("staged base selectors require two exact independent direct leaves")
		}
		for owner in staged.graph.direct if len(staged.graph.observed[owner]) != 0 {
			error("staged base selectors require dependency-free providers")
		}
		if len(chosenRows) == 0 {error("empty staged selector projection is outside this publisher scope")}
	}
	verified: #VerifiedStagedBaseSelectors & {
		graph: {for k, v in staged.graph if k != "original_closure" {(k): v}}
		metrics: {
			for row in chosenRows if row.kind == "metric" {(row.id): {for k, v in row if list.Contains(["binding", "payload", "explicit_requirement"], k) {(k): v}}}
		}
		spans: {
			for row in chosenRows if row.kind == "span" {(row.id): {for k, v in row if k != "kind" && k != "id" {(k): v}}}
		}
	}
	publication: authoredPublication
	warnings: list.Concat([
		[for i, p in authoredImports.metrics if len(metricMatches[i]) == 0 {{UnmatchedImport: {pattern: p, signal: "metrics"}}}],
		[for i, p in authoredImports.spans if len(spanMatches[i]) == 0 {{UnmatchedImport: {pattern: p, signal: "spans"}}}],
	])
}
