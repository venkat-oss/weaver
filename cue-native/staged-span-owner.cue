@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

stagedSpanOwnerReceipt: {
	format: "weaver.cue/staged-span-owner/1"
	let row = stagedDependencyPayload.symbols[0]
	graph:   stagedDependencyPayload.graph
	binding: row.binding
	let symbol = row.binding.symbol
	let selected = row.binding.selected_owner
	selected_span: (#StagedBaseSnapshot & {key: symbol, document: _stagedPayloadPackages[selected]}).result
	if selected_span.owner != selected || selected_span.payload != row.payload {
		error("selected staged span readback differs from bound payload: \(symbol.id)")
	}
	offered_spans: [
		for encounter in row.binding.encounters {
			let offered = (#StagedBaseSnapshot & {key: symbol, document: _stagedPayloadPackages[encounter.via]}).result
			let defining = (#StagedBaseSnapshot & {key: symbol, document: _stagedPayloadPackages[encounter.original_owner]}).result
			if offered.owner != encounter.original_owner || defining != offered {
				error("staged span refinement offer differs from defining owner: \(symbol.id)")
			}
			via: encounter.via
			offered
		},
	]
}
