@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

// Distinguish current graph selection from a direct package's historical
// attribution. This bounded report is not an adapter for staged packaging.
#PublishedPairReadbackRequest: {
	root!: #StagedDependencyHeader & {dependencies: [#DependencyGraphURL, #DependencyGraphURL]}
	metric!: #PublishedWitnessRequest & {key: {kind: "metric"}}
	span!: #PublishedWitnessRequest & {key: {kind: "span"}}
}
publishedPairReadbackRequest: #PublishedPairReadbackRequest
let request = publishedPairReadbackRequest
let metricBranch = request.metric.container
let spanBranch = request.span.container
publishedDependencyWitnessInput: symbols: [request.metric, request.span]

let historical = publishedDependencyWitness
let historicalMetric = historical.symbols[0]
let historicalSpan = historical.symbols[1]
let old = historicalMetric.observed_owner
let new = historicalSpan.observed_owner
let supplied = publishedDependencyWitnessInput.packages
let claimed = #DependencyGraphEvidence & {
	root_schema_url: request.root.schema_url
	direct:          request.root.dependencies
	packages: {
		for url, witness in supplied {
			(url): {
				direct: witness.authored.dependencies
				wire_closure: list.Concat([for k, deps in witness.wire if k == "dependencies" {deps}])
			}
		}
	}
}
let selectedGraph = (#SelectDependencyGraph & {input: claimed}).output
let oldRelease = #ReleaseURL & {url: old}
let newRelease = #ReleaseURL & {url: new}

publishedMetricSpanReadback: {
	format:  "weaver.cue/published-metric-span-readback/1"
	history: historical
	if metricBranch == spanBranch ||
		list.SortStrings(request.root.dependencies) != list.SortStrings([metricBranch, spanBranch]) {
		error("published pair requires exactly the two witnessed direct branches")
	}
	if !historicalMetric.payload_match || !historicalSpan.payload_match {
		error("published pair requires independent historical payload agreement")
	}
	if old == new || oldRelease.family != newRelease.family ||
		len([for k, _ in supplied {k}]) != 4 {
		error("published pair requires two exact compatible versions and four independent packages")
	}

	// The historical branch's authored direct list MUST remain empty. Only
	// the observed wire closure supplies the old URL during selection.
	if len(historical.containers[metricBranch].authored_direct) != 0 ||
		historical.containers[metricBranch].historical_wire_closure != [old] ||
		historical.containers[spanBranch].authored_direct != [new] ||
		historical.containers[spanBranch].historical_wire_closure != [new] {
		error("published pair requires one historical-only branch and one authored current branch")
	}
	for owner in [old, new] {
		if len(historical.containers[owner].authored_direct) != 0 ||
			len(historical.containers[owner].historical_wire_closure) != 0 {
			error("published pair requires exact dependency-free defining packages")
		}
	}
	current: {
		graph: selectedGraph
		if !list.Contains(graph.closure, new) || list.Contains(graph.closure, old) ||
			len(graph.closure) != 3 {
			error("published pair does not select the independently witnessed newer owner")
		}
		symbols: [
			for row in historical.symbols
			let requested = row.key
			let bound = (#BindDependencySymbol & {
				graph: selectedGraph
				key:   row.key
				input: [{via: row.container, original_owner: row.observed_owner}]
			}).binding
			let wire = supplied[bound.selected_owner].wire
			let rows = (#StagedWireLookup & {key: row.key, document: wire}).rows {
				binding: bound
				if bound.selected_owner != new {
					error("published symbol did not bind to selected current owner: \(row.key.id)")
				}
				if len(rows) != 1 {error("selected published owner has no unique symbol: \(row.key.id)")}
				if len(rows) == 1 {
					let chosenRow = rows[0] & {provenance?: _|_, ...}
					let projection = #StagedReadSignal & {key: requested, row: chosenRow, document: wire}
					if (#IsExcluded & {input: chosenRow}).value {
						error("selected published symbol is excluded: \(row.key.id)")
					}
					if projection.owner != bound.selected_owner {
						error("selected published symbol is not local to its exact defining owner: \(row.key.id)")
					}
					payload:              projection.payload
					binding_order:        projection.binding_order
					explicit_requirement: projection.wire_requirement
				}
			},
		]
	}
}
