@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

mixedRelayInput: #MixedRelayInput
let selected = (#MixedRelaySelection & {input: mixedRelayInput}).output

mixedRelaySelectorProjection: {
	dependency_graph: selected.dependency_graph
	candidates: {
		for kind, offers in selected.offers {
			let symbolKind = {
				if kind == "events" {"event"}
				if kind == "metrics" {"metric"}
			}
			(kind): {
				for name, entries in offers {
					(name): (#ChooseMixedRelayOffer & {
						graph: selected.dependency_graph
						key: {kind: symbolKind, namespace: "base", id: name}
						offers: entries
					}).output
				}
			}
		}
	}
}
