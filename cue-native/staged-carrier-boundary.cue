@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

#ArtifactSHA256: string & =~"^[0-9a-f]{64}$"

#CarrierArtifact: {
	manifest_sha256: #ArtifactSHA256
	wire_sha256:     #ArtifactSHA256
}

#CarrierCoordinate: {
	package_url: #DependencyGraphURL
	symbol:      #StagedBaseKey
	artifacts:   #CarrierArtifact
}

#StagedCarrierFact: {
	coordinate: #CarrierCoordinate
} & ({
	present:   false
	snapshot?: _|_
} | {
	present:  true
	snapshot: #StagedOfferSnapshot
})

// Executed against one exact immutable decoded wire artifact, after its
// manifest + physical dependency closure have been independently verified.
// The trusted adapter computes identity from the bytes it actually decodes;
// hash text alone cannot authenticate a decoded document.
#InspectStagedCarrier: {
	coordinate: #CarrierCoordinate
	document:   #StagedWire
	let identity = coordinate
	let packet = document
	let symbolKey = identity.symbol
	let rows = (#StagedWireLookup & {key: symbolKey, document: packet}).rows
	result: #StagedCarrierFact & {
		coordinate: identity
		if packet.schema_url != identity.package_url {
			error("staged carrier document does not belong to its exact package coordinate")
		}
		if len(rows) == 0 {present: false}
		if len(rows) > 1 {
			error("multiple base rows at a single staged carrier coordinate: \(identity.package_url) / \(symbolKey.id)")
		}
		if len(rows) == 1 {
			present: true
			snapshot: (#StagedBaseSnapshot & {key: symbolKey, document: packet}).result
		}
	}
}

// Internal proof handoff only. Negative facts must be carried explicitly;
// omission does not mean absent. Neither a caller-provided table nor
// bare package headers can substitute for the checked carrier cells.
#CompleteStagedCarrierBoundary: {
	graph: #SelectedDependencyGraph & {root_schema_url: #DependencyGraphURL}
	binding: #DependencySymbolBinding & {symbol: #StagedBaseKey}
	root_manifest_sha256: #ArtifactSHA256
	catalogs: [#DependencyGraphURL]: #CarrierArtifact
	cells: [#DependencyGraphURL]~(URL,_): #StagedCarrierFact & {
		coordinate: {
			package_url: URL
			symbol:      binding.symbol
			artifacts:   catalogs[URL]
		}
	}
	let g = graph
	let b = binding
	let expected = list.SortStrings([for url, _ in g.observed if url != g.root_schema_url {url}])
	let actual = list.SortStrings([for url, _ in cells {url}])
	let catalogURLs = list.SortStrings([for url, _ in catalogs {url}])
	let observedFacts = cells
	let rootDigest = root_manifest_sha256
	result: {
		if actual != expected || catalogURLs != expected {
			error("staged carrier table must cover the exact observed provider inventory")
		}

		// Export concrete values across an evaluator boundary. Re-entering
		// the graph planner with lazy references here triggers CUE cycles.
		seed: {
			graph:   g
			binding: b
			snapshots: {for url, cell in observedFacts if cell.present {(url): cell.snapshot}}
		}
		receipt: {
			root_manifest_sha256: rootDigest
			coordinates: [for url in expected {observedFacts[url].coordinate}]
		}
	}
}
