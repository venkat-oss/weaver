@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"encoding/json"
	"list"
)

// One step of reverse reachability over qualified, independently
// decoded symbol carriers. Silent branches are not path evidence.
#StagedWitnessStep: {
	observed: [#DependencyGraphURL]: [...#DependencyGraphURL]
	qualified: [...#DependencyGraphURL]
	reachable: [...#DependencyGraphURL]

	let current = reachable
	let edges = observed
	let next = {
		for url in current {(url): true}
		for url in qualified
		if len([for child in edges[url] if list.Contains(current, child) {child}]) > 0 {(url): true}
	}
	result: json.Unmarshal(json.Marshal(list.SortStrings([for url, _ in next {url}])))
}

// Strict post-verification decision prototype. graph and binding are
// projected from stagedDependencyPayload, not trusted from an authored
// request. snapshots come from #StagedBaseSnapshot over the independently
// validated packages, for exactly the kind/ID in the binding. The caller
// must not omit snapshots of packages that publish that same kind/ID.
#StagedOfferSnapshot: {
	owner: #DependencyGraphURL
	binding_order: [...string] & list.UniqueItems()
	explicit_requirement: {requirement_level?: #SignalRequirement}
	payload: {...}
	refinement_id?: string
}

#ProveStagedOffer: {
	graph: #SelectedDependencyGraph
	binding: #DependencySymbolBinding & {symbol: #StagedBaseKey}
	snapshots: [#DependencyGraphURL]: #StagedOfferSnapshot
	let selectedURL = binding.selected_owner
	let symbolKey = binding.symbol
	let verifiedSnapshots = snapshots
	snapshots: [#DependencyGraphURL]: {
		if symbolKey.kind == "metric" {payload: #ResolvedMetric & {name: symbolKey.id}}
		if symbolKey.kind == "span" {
			payload: #ResolvedSpan & {type: symbolKey.id}
			refinement_id: symbolKey.id
		}
		if symbolKey.kind == "event" {
			payload: #ResolvedEvent & {name: symbolKey.id}
			refinement_id: symbolKey.id
		}
	}
	let selectedRelease = #ReleaseURL & {url: selectedURL}
	if graph.selected_by_family[selectedRelease.family] != selectedURL ||
		!list.Contains(graph.closure, selectedURL) {
		error("staged winner is not the exact selected family release: \(symbolKey.id)")
	}
	if len([for url, _ in verifiedSnapshots if url == selectedURL {url}]) != 1 {
		error("staged symbol absent from exact selected owner: \(symbolKey.id)")
	}
	if len([for url, _ in verifiedSnapshots if url == selectedURL {url}]) == 1 {
		let winner = verifiedSnapshots[selectedURL]
		if winner.owner != selectedURL || (#IsExcluded & {input: winner.payload}).value {
			error("staged winner is not an eligible local exact definition: \(symbolKey.id)")
		}
		selected: winner
	}
	witnesses: [
		for offer in binding.encounters {
			let origin = offer.original_owner
			let via = offer.via
			let original = verifiedSnapshots[origin]
			let family = (#ReleaseURL & {url: origin}).family
			let observedEdges = graph.observed
			if !list.Contains(graph.direct, via) || graph.selected_by_family[family] != selectedURL ||
				original.owner != origin || (#IsExcluded & {input: original.payload}).value {
				error("staged encounter is not an eligible direct offer for the selected family: \(symbolKey.id) / \(via)")
			}
			for url, snapshot in verifiedSnapshots
			if snapshot.owner == origin && snapshot != original {
				error("staged carrier differs from exact origin: \(symbolKey.id) / \(url)")
			}
			let candidates = [for url, snapshot in verifiedSnapshots if snapshot == original {url}]

			// At most eight upward steps after the origin: the authored
			// graph counts root + direct + up to eight dependent nodes.
			// Do not count providers or pick a first path in a diamond.
			let p0 = [origin]
			let p1 = (#StagedWitnessStep & {observed: observedEdges, qualified: candidates, reachable: p0}).result
			let p2 = (#StagedWitnessStep & {observed: observedEdges, qualified: candidates, reachable: p1}).result
			let p3 = (#StagedWitnessStep & {observed: observedEdges, qualified: candidates, reachable: p2}).result
			let p4 = (#StagedWitnessStep & {observed: observedEdges, qualified: candidates, reachable: p3}).result
			let p5 = (#StagedWitnessStep & {observed: observedEdges, qualified: candidates, reachable: p4}).result
			let p6 = (#StagedWitnessStep & {observed: observedEdges, qualified: candidates, reachable: p5}).result
			let p7 = (#StagedWitnessStep & {observed: observedEdges, qualified: candidates, reachable: p6}).result
			let p8 = (#StagedWitnessStep & {observed: observedEdges, qualified: candidates, reachable: p7}).result
			if !list.Contains(p8, via) {
				error("staged direct offer has no complete authored carrier route: \(symbolKey.id) via \(via)")
			}
			encounter:          offer
			witnessed_carriers: p8
		},
	]
}
