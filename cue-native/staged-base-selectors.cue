@version(v0.17.0)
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
#BoundedSelectorPatterns: [#SelectorPattern, ...#SelectorPattern] & list.MaxItems(16)
#StagedSelectorsDefinition: {
	file_format!: "definition/2"
	imports!: {
		metrics!: #BoundedSelectorPatterns
		spans?:   #BoundedSelectorPatterns
		events?:  #BoundedSelectorPatterns
	}
}
_stagedSelectorsDefinition: [#StagedSelectorsDefinition]
_stagedSelectorsManifest: [#StagedSelectorsManifest]
let authored = _stagedSelectorsManifest[0]
let authoredImports = _stagedSelectorsDefinition[0].imports
let importsEvents = authoredImports.events != _|_
let spanPatterns = list.Concat([for k, v in authoredImports if k == "spans" {v}])
let eventPatterns = list.Concat([for k, v in authoredImports if k == "events" {v}])
let metricsOnly = len(spanPatterns) == 0 && len(eventPatterns) == 0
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

// Names are offered by direct dependency packages, never by an arbitrary
// staged transitive package. Filter visibility before matching, like stock V2.
let directWires = [for url in stagedDependencyGraph.direct {_stagedPayloadPackages[url]}]

// A hidden exact name
// leaves its authored selector occurrence unmatched; it is not exported.
let metricCandidates = list.SortStrings([for n, _ in {
	for wire in directWires for row in wire.registry.metrics
	if !(#IsExcluded & {input: row}).value {(row.name): true}
} {n}])
let spanCandidates = list.SortStrings([for n, _ in {
	for wire in directWires for row in wire.registry.spans
	if !(#IsExcluded & {input: row}).value {(row.type): true}
} {n}])
let eventCandidates = list.SortStrings([for n, _ in {
	if importsEvents {
		for wire in directWires for row in wire.registry.events
		if !(#IsExcluded & {input: row}).value {(row.name): true}
	}
} {n}])
let metricMatches = [for p in authoredImports.metrics {(#ScopedStagedSelector & {names: metricCandidates, pattern: p}).matched}]
let spanMatches = [for p in spanPatterns {(#ScopedStagedSelector & {names: spanCandidates, pattern: p}).matched}]
let eventMatches = [for p in eventPatterns {(#ScopedStagedSelector & {names: eventCandidates, pattern: p}).matched}]
let eventIDs = list.SortStrings([for name, _ in {for match in eventMatches for n in match {(n): true}} {name}])
let metricIDs = list.SortStrings([for name, _ in {for match in metricMatches for n in match {(n): true}} {name}])
let spanIDs = list.SortStrings([for name, _ in {for match in spanMatches for n in match {(n): true}} {name}])
let selectorKeys = list.Concat([
	[for metricID in metricIDs {{kind: "metric", namespace: "base", id: metricID}}],
	[for spanID in spanIDs {{kind: "span", namespace: "base", id: spanID}}],
	[for eventID in eventIDs {{kind: "event", namespace: "base", id: eventID}}],
])
stagedDependencySymbols: selectorKeys

let staged = stagedDependencyPayload
let usesRelay = len(_cliOwnerURLs) == 5
let relayProof = {
	if usesRelay {
		let verifiedGraph = {for k, v in staged.graph if k != "original_closure" {(k): v}}
		let routes = [for branch in staged.graph.direct {#StagedLinearPublicationRoute & {graph: verifiedGraph, via: branch}}]
		let older = ([for route in routes if !route.is_relay {route}] & [{...}])[0]
		let newer = ([for route in routes if route.is_relay {route}] & [{...}])[0]
		let oldLeaf = older.leaf
		let newLeaf = newer.leaf
		let oldVersion = #ReleaseURL & {url: oldLeaf}
		let newVersion = #ReleaseURL & {url: newLeaf}
		if oldLeaf == newLeaf || oldVersion.family != newVersion.family ||
			len(staged.graph.observed[oldLeaf]) != 0 || len(staged.graph.observed[newLeaf]) != 0 ||
			len(staged.graph.original_closure) != 5 || len(staged.graph.closure) != 4 {
			error("staged selectors require one relay on the independently selected compatible leaf route")
		}
		old_owner: oldLeaf
		new_owner: newLeaf
		old_via:   older.via
		new_via:   newer.via
		relay:     newer.direct_hop
	}
}
let chosenRows = [for item in staged.symbols {
	let bind = item.binding
	let owner = bind.selected_owner
	let checked = (#StagedBaseSnapshot & {key: bind.symbol, document: _stagedPayloadPackages[owner]}).result

	// Snapshot equality already includes annotations and therefore proves
	// that the validated base and its same-ID alias share visibility.
	if (#IsExcluded & {input: checked.payload}).value {
		error("selected staged symbol or alias is excluded: \(bind.symbol.id)")
	}
	if checked.owner != owner || checked.payload != item.payload {
		error("selector output differs from the independently selected exact owner: \(bind.symbol.id)")
	}
	if !usesRelay && bind.encounters != [{via: owner, original_owner: owner}] {
		error("selector output requires an independently selected direct exact leaf: \(bind.symbol.id)")
	}
	if usesRelay {
		if owner != relayProof.new_owner || len(bind.encounters) != 1 {
			error("relay selector requires one offer and the independently selected current owner: \(bind.symbol.id)")
		}
		for encounter in bind.encounters {
			let fromOld = encounter.via == relayProof.old_via && encounter.original_owner == relayProof.old_owner
			let fromRelay = encounter.via == relayProof.new_via && encounter.original_owner == relayProof.new_owner
			if !fromOld && !fromRelay {
				error("selector offer owner does not match its independently observed route: \(bind.symbol.id)")
			}
			let defining = (#StagedBaseSnapshot & {key: bind.symbol, document: _stagedPayloadPackages[encounter.original_owner]}).result
			let offer = (#StagedBaseSnapshot & {key: bind.symbol, document: _stagedPayloadPackages[encounter.via]}).result
			if offer != defining {
				error("selector offer alias differs from independently observed owner: \(bind.symbol.id)")
			}
			if fromRelay {
				let relayed = (#StagedBaseSnapshot & {key: bind.symbol, document: _stagedPayloadPackages[relayProof.relay]}).result
				if relayed != checked {error("selector relay does not match independently selected owner: \(bind.symbol.id)")}
			}
		}
	}
	if bind.symbol.kind != "span" && list.SortStrings(checked.binding_order) != checked.binding_order {
		error("staged \(bind.symbol.kind) publisher cannot preserve this binding order")
	}
	kind:                 bind.symbol.kind
	id:                   bind.symbol.id
	binding:              bind
	payload:              checked.payload
	binding_order:        checked.binding_order
	explicit_requirement: checked.explicit_requirement
}]
let authoredPublication = publication
stagedPublicationSeed: {
	proof: {
		root_manifest:   _stagedSelectorsManifest
		root_definition: _stagedSelectorsDefinition
		if importsEvents && len(spanPatterns) != 0 {
			error("staged base selectors cannot combine spans and events")
		}
		if metricsOnly {
			// Existence of a canonical exact-name list is part of the required
			// verified seed, so unresolved/ambiguous selectors cannot emit.
			metric_only_exact: authoredImports.metrics & [#SelectorExactID, ...#SelectorExactID]
			if usesRelay {error("staged metrics-only selectors require two exact independent direct leaves")}
		}
		if !usesRelay {
			if importsEvents {error("staged event selectors currently require the witnessed compatible owner relay")}
			if list.SortStrings(_cliOwnerURLs) != list.SortStrings([for pin in authored.dependencies {pin.schema_url}]) {
				error("staged base selectors require the exact authored provider set")
			}
			if staged.graph.closure != list.SortStrings(staged.graph.direct) || len(staged.graph.original_closure) != 2 {
				error("staged base selectors require two exact independent direct leaves")
			}
			for owner in staged.graph.direct if len(staged.graph.observed[owner]) != 0 {
				error("staged base selectors require dependency-free providers")
			}
		}
		if usesRelay {
			if list.SortStrings(_cliOwnerURLs) != list.SortStrings(staged.graph.original_closure) {
				error("staged relay selectors require the exact authored provider closure")
			}
			route: relayProof
			let fromOlder = [for row in chosenRows for offer in row.binding.encounters if offer.via == relayProof.old_via {row.kind}]
			let fromNewer = [for row in chosenRows for offer in row.binding.encounters if offer.via == relayProof.new_via {row.kind}]
			let pairedKind = {
				if importsEvents {kind: "event"}
				if !importsEvents {kind: "span"}
			}.kind
			if len(fromOlder) == 0 || !list.Contains(fromNewer, "metric") || !list.Contains(fromNewer, pairedKind) {
				error("staged relay selectors require one upgraded old offer and both signal kinds through the relay")
			}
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
		if importsEvents {
			events: {
				for row in chosenRows if row.kind == "event" {(row.id): {for k, v in row if k != "kind" && k != "id" {(k): v}}}
			}
		}
	}
	publication: authoredPublication
	warnings: list.Concat([
		[for i, p in authoredImports.metrics if len(metricMatches[i]) == 0 {{UnmatchedImport: {pattern: p, signal: "metrics"}}}],
		[for i, p in spanPatterns if len(spanMatches[i]) == 0 {{UnmatchedImport: {pattern: p, signal: "spans"}}}],
		[for i, p in eventPatterns if len(eventMatches[i]) == 0 {{UnmatchedImport: {pattern: p, signal: "events"}}}],
	])
}
