// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"encoding/json"
	"list"
)

#MixedRelayCatalog: {
	schema_url: #DependencyGraphURL
	direct: [#DependencyGraphURL & !=schema_url]
	wire_closure: direct
	rows: [ID=string]: {
		id:    ID
		owner: direct[0]
		explicit_requirement: {requirement_level?: #SignalRequirement}
		payload: name: ID
	}
} & ({
	kind: "metrics"
	rows: [string]: payload: #ResolvedMetric & {provenance?: _|_, entity_associations?: _|_}
} | {
	kind: "events"
	rows: [string]: payload: #ResolvedEvent & {provenance?: _|_, entity_associations?: _|_}
})

// A standalone projection, not a second registry authority. The canonical
// selector may adopt these bound receipts after adding shared host glob rows.
// This lane has two independent observed relay→leaf edges and no upgrades.
mixedRelayInput: {
	root: #DependencyGraphURL
	providers: [#DependencyGraphURL, #DependencyGraphURL] & list.UniqueItems()
	catalogs: [string]: #MixedRelayCatalog
}

let urls = mixedRelayInput.providers
let branches = [for url in urls {mixedRelayInput.catalogs[url]}]
let evidence = {
	direct:          urls
	root_schema_url: mixedRelayInput.root
	packages: {
		for branch in branches {
			(branch.schema_url): {direct: branch.direct, wire_closure: branch.wire_closure}
			(branch.direct[0]): {direct: [], wire_closure: []}
		}
	}
}
let selectedGraph = (#SelectDependencyGraph & {input: evidence}).output
let checks = {
	pins: [for i, url in urls {url & branches[i].schema_url}]
	exactCatalogs: list.SortStrings(urls) & list.SortStrings([for url, _ in mixedRelayInput.catalogs {url}])
	disjoint: [for url in urls {url}, for branch in branches {branch.direct[0]}] & list.UniqueItems()
	noSupersession: list.SortStrings(disjoint) & selectedGraph.closure
	bothKinds: ["events", "metrics"] & list.SortStrings([for branch in branches {branch.kind}])
}

mixedRelaySelectorProjection: {
	if len(json.Marshal(checks)) > 0 {
		dependency_graph: selectedGraph
		candidates: {
			for branch in branches {
				(branch.kind): {
					for id, entry in branch.rows
					if !(#IsExcluded & {input: entry.payload}).value {
						(id): {
							row: entry
							let signalKind = {
								if branch.kind == "events" {"event"}
								if branch.kind == "metrics" {"metric"}
							}
							binding: (#BindDependencySymbol & {
								graph: (#SelectDependencyGraph & {input: evidence}).output
								key: {kind: signalKind, namespace: "base", id: entry.id}
								input: [{via: branch.schema_url, original_owner: entry.owner}]
							}).binding
						}
					}
				}
			}
		}
	}
}
