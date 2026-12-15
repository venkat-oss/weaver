@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import "encoding/json"

_confirmedDependencyReport: {
	graph: {#SelectedDependencyGraph..., original_closure: [...#DependencyGraphURL]}
	symbols: [...{binding: #DependencySymbolBinding, ...}]
}
_rootCarrierDigest: #ArtifactSHA256
_carrierPairDigests: [...#CarrierArtifact]

let frozenCatalogs = {
	if len(_cliProviders) != len(_carrierPairDigests) {
		error("staged carrier digest list differs from frozen package inputs")
	}
	if len(_cliProviders) == len(_carrierPairDigests) {
		for i, pair in _cliProviders {(pair.manifest[0].schema_url): _carrierPairDigests[i]}
	}
}
let verifiedGraph = {for field, datum in _confirmedDependencyReport.graph if field != "original_closure" {(field): datum}}
let wires = _stagedPayloadPackages

// Export this seed as concrete bytes before re-entering CUE for the
// reachability proof. No root or package can supply this bridge data.
stagedEventCarrierSeeds: [
	for item in _confirmedDependencyReport.symbols
	let requested = item.binding
	if requested.symbol.kind == "event" {
		let symbolKey = requested.symbol
		let cellData = {
			for url, digest in frozenCatalogs {
				(url): (#InspectStagedCarrier & {
					coordinate: {package_url: url, symbol: symbolKey, artifacts: digest}
					document: wires[url]
				}).result
			}
		}
		let verifiedBoundary = (#CompleteStagedCarrierBoundary & {
			graph:                verifiedGraph
			binding:              requested
			root_manifest_sha256: _rootCarrierDigest
			catalogs:             frozenCatalogs
			cells:                cellData
		}).result
		{seed_json: json.Marshal(verifiedBoundary.seed), receipt: verifiedBoundary.receipt}
	},
]
