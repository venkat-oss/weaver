@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"encoding/json"
	"list"
)

#PublishedWitnessRequest: {
	container!: #DependencyGraphURL
	key!:       #StagedBaseKey
}

#PublishedDependencyWitnessInput: {
	packages!: [#DependencyGraphURL]: {
		authored!: #StagedDependencyHeader
		wire!:     #StagedWire
	}
	symbols!: [...#PublishedWitnessRequest] & list.UniqueItems()
}

publishedDependencyWitnessInput: #PublishedDependencyWitnessInput

// This observation is deliberately disconnected from #SelectDependencyGraph.
// Historical reachability and exact payload agreement cannot attest a missing
// authored edge or select the winner of the current resolution.
publishedDependencyWitness: {
	let evidence = publishedDependencyWitnessInput
	containers: {
		for exact, package in evidence.packages {
			(exact): {
				authored_direct: package.authored.dependencies
				historical_wire_closure: list.Concat([for k, deps in package.wire if k == "dependencies" {deps}])
				if package.authored.schema_url != exact || package.wire.schema_url != exact {
					error("published package identity differs from input key: \(exact)")
				}
			}
		}
	}
	symbols: [
		for requested in evidence.symbols
		let containerDoc = evidence.packages[requested.container].wire
		let offered = (#StagedWireLookup & {key: requested.key, document: containerDoc}).rows
		let rowWithSource = (offered & [{...}])[0]
		let offerView = #StagedReadSignal & {key: requested.key, document: containerDoc, row: rowWithSource}
		let historicalOwner = offerView.owner {
			container:       requested.container
			key:             requested.key
			observed_owner:  historicalOwner
			authored_direct: list.Contains(evidence.packages[requested.container].authored.dependencies, historicalOwner)
			if historicalOwner == requested.container {
				error("published witness requires independently attributed re-export")
			}
			let available = list.Contains([for exact, _ in evidence.packages {exact}], historicalOwner)
			if !available {
				error("missing independent published owner: \(historicalOwner)")
			}
			if available && historicalOwner != requested.container {
				let originDoc = evidence.packages[historicalOwner].wire
				let originRows = (#StagedWireLookup & {key: requested.key, document: originDoc}).rows
				let originalRow = (originRows & [{provenance?: _|_, ...}])[0]
				let originView = #StagedReadSignal & {key: requested.key, document: originDoc, row: originalRow}
				payload_match: true & (offerView.payload == originView.payload &&
					offerView.binding_order == originView.binding_order &&
					json.Marshal(offerView.wire_requirement) == json.Marshal(originView.wire_requirement))
				if (#IsExcluded & {input: rowWithSource}).value || (#IsExcluded & {input: originalRow}).value {
					error("excluded symbol cannot be a published witness: \(requested.key.id)")
				}
			}
		},
	]
}
