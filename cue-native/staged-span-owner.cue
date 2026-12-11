// SPDX-License-Identifier: Apache-2.0

package registry

// A selected, concrete span is not a new local declaration. Keep its owner,
// authored presence and physical binding order separate from its canonical
// value. Read the actual stock self-shaped refinement instead of inventing it.
#StagedSpanSnapshot: {
	key: #StagedBaseKey & {kind: "span"}
	document: #StagedWire
	let symbol = key
	let wire = document
	let lookup = (#StagedWireLookup & {key: symbol, document: wire}).rows
	let span = (lookup & [{...}])[0]
	let aliases = [for item in document.refinements.spans if item.id == key.id {item}]
	let aliasRow = (aliases & [{id: key.id, type: key.id, ...}])[0]
	let view = #StagedReadSignal & {key: symbol, row: span, document: wire}
	let selfAlias = #StagedReadSignal & {
		key: symbol
		row: {for field, value in aliasRow if field != "id" {(field): value}}
		document: wire
	}
	if view.owner != selfAlias.owner || view.payload != selfAlias.payload ||
		view.binding_order != selfAlias.binding_order || view.wire_requirement != selfAlias.wire_requirement {
		error("staged same-ID span refinement differs from base: \(key.id)")
	}
	result: {
		owner:                view.owner
		payload:              #ResolvedSpan & view.payload
		binding_order:        view.binding_order
		explicit_requirement: view.wire_requirement
		refinement_id:        aliasRow.id
	}
}

_stagedSpanInput: {
	stagedDependencyGraphInput!: #StagedDependencyGraphInput
	stagedDependencyWire!: [#DependencyGraphURL]: #StagedWire
	stagedDependencySymbols!: [#StagedBaseKey & {kind: "span"}]
}

stagedDependencyGraphInput: _stagedSpanInput.stagedDependencyGraphInput
stagedDependencyWire:       _stagedSpanInput.stagedDependencyWire
stagedDependencySymbols:    _stagedSpanInput.stagedDependencySymbols

stagedSpanOwnerReceipt: {
	format: "weaver.cue/staged-span-owner/1"
	let row = stagedDependencyPayload.symbols[0]
	graph:   stagedDependencyPayload.graph
	binding: row.binding
	let symbol = row.binding.symbol
	let selected = row.binding.selected_owner
	selected_span: (#StagedSpanSnapshot & {key: symbol, document: _stagedPayloadPackages[selected]}).result
	if selected_span.owner != selected || selected_span.payload != row.payload {
		error("selected staged span readback differs from bound payload: \(symbol.id)")
	}
	offered_spans: [
		for encounter in row.binding.encounters {
			let offered = (#StagedSpanSnapshot & {key: symbol, document: _stagedPayloadPackages[encounter.via]}).result
			let defining = (#StagedSpanSnapshot & {key: symbol, document: _stagedPayloadPackages[encounter.original_owner]}).result
			if offered.owner != encounter.original_owner || defining != offered {
				error("staged span refinement offer differs from defining owner: \(symbol.id)")
			}
			via: encounter.via
			offered
		},
	]
}
