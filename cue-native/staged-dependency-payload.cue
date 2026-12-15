@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"encoding/json"
	"list"
)

// A readback projection, not a second schema for semantic payloads. All
// returned fields are checked against the canonical resolved types.
#StagedBaseKey: #DependencySymbolKey & {
	kind:      "metric" | "span" | "event"
	namespace: "base"
}
#StagedWire: {
	file_format: "resolved/2.0"
	schema_url:  #DependencyGraphURL
	dependencies?: [...#DependencyGraphURL] & list.UniqueItems()
	attribute_catalog: [...{key: string, ...}]
	registry: {
		attributes: [...(int & >=0)] & list.UniqueItems()
		metrics: [...{name: string, ...}]
		spans: [...{type: string, ...}]
		events?: [...{name: string, ...}]
		...
	}
	...
}
stagedDependencyWire: [#DependencyGraphURL]: #StagedWire
stagedDependencySymbols: [...#StagedBaseKey] & list.UniqueItems()

_stagedPayloadPackages: {
	for exact, document in stagedDependencyWire {
		(exact): document & {
			schema_url: exact
			// Read provenance against the observed physical ordering, not
			// the sorted header, and prove its exact identity first.
			if document.dependencies != _|_ {
				if document.dependencies != stagedDependencyGraphInput.packages[exact].wire.dependencies {
					error("staged payload dependencies disagree with wire header for \(exact)")
				}
			}
			if document.dependencies == _|_ {
				if len(stagedDependencyGraphInput.packages[exact].wire.dependencies) != 0 {
					error("staged payload omits witnessed dependencies for \(exact)")
				}
			}
		}
	}
}

#StagedProvenance: {source: int & >=0}

#StagedWireSource: {
	container: #DependencyGraphURL
	dependencies: [...#DependencyGraphURL]
	row: {...}
	let sources = [for k, value in row if k == "provenance" {value}]
	owner: #DependencyGraphURL
	if len(sources) == 0 {owner: container}
	if len(sources) == 1 {
		if (sources[0] & #StagedProvenance) == _|_ {
			owner: error("unsupported staged provenance")
		}
		if (sources[0] & #StagedProvenance) != _|_ {
			owner: dependencies[sources[0].source]
		}
	}
}

#StagedWireLookup: {
	key:      #StagedBaseKey
	document: #StagedWire
	rows: [...{...}]
	if key.kind == "metric" {
		rows: [for metric in document.registry.metrics if metric.name == key.id {metric}]
	}
	if key.kind == "span" {
		rows: [for span in document.registry.spans if span.type == key.id {span}]
	}
	if key.kind == "event" {
		rows: [for event in document.registry.events if event.name == key.id {event}]
	}
}

#StagedWireUse: {base: int & >=0, requirement_level: #Requirement, sampling_relevant?: bool}

#StagedWireBinding: {
	use: {...}
	document:    #StagedWire
	signalOwner: #DependencyGraphURL
	kind:        "metric" | "span" | "event"
	let bound = document.attribute_catalog[use.base]
	let owner = (#StagedWireSource & {
		container: document.schema_url
		dependencies: list.Concat([for k, deps in document if k == "dependencies" {deps}])
		row: bound
	}).owner
	key: bound.key
	if (use & #StagedWireUse) == _|_ {key: error("unsupported staged attribute binding")}

	value: {
		#ResolvedAttributeUse...
		sampling_relevant?: bool
		// Scoped readback admits owned published base attributes, not
		// transitive attribute suppliers independent of the signal.
		if owner != signalOwner {error("unwitnessed binding owner for \(bound.key)")}
		for k, v in bound if k != "key" && k != "provenance" {(k): v}
		provenance: source: owner
		requirement_level: use.requirement_level
		if kind == "span" {
			for k, v in use if k == "sampling_relevant" {sampling_relevant: v}
		}
		if kind != "span" && use.sampling_relevant != _|_ {
			error("\(kind) binding cannot carry span sampling metadata")
		}
	}
	localUse: use.base
}

#StagedReadSignal: {
	key: #StagedBaseKey
	row: {...}
	document: #StagedWire
	let inputRow = row
	owner: (#StagedWireSource & {
		container: document.schema_url
		dependencies: list.Concat([for k, deps in document if k == "dependencies" {deps}])
		row: inputRow
	}).owner
	let signalURL = owner
	let signalKind = key.kind
	let wire = document
	let uses = list.Concat([for k, a in row if k == "attributes" {a}])
	let bound = [for link in uses {
		#StagedWireBinding & {use: link, document: wire, kind: signalKind, signalOwner: signalURL}
	}]
	let keys = [for b in bound {b.key}] & list.UniqueItems()
	binding_order: keys
	wire_requirement: {for k, v in row if k == "requirement_level" {(k): v}}
	let shape = {
		for k, v in row if k != "attributes" && k != "provenance" && k != "requirement_level" {(k): v}
		requirement_level: *"recommended" | #SignalRequirement
		for k, v in row if k == "requirement_level" {(k): v}
		attributes: {for i, name in keys {(name): bound[i].value}}
	}

	// Links and associations contain foreign physical references; do
	// not accidentally carry their indices into canonical payloads.
	for k, _ in row if k == "links" || k == "entity_associations" {
		error("unsupported staged signal field \(k) for \(key.id)")
	}
	if key.kind == "metric" {
		payload: #ResolvedMetric & shape & {provenance: source: owner}
	}
	if key.kind == "span" {payload: #ResolvedSpan & shape}
	if key.kind == "event" {
		payload: #ResolvedEvent & shape & {name: key.id, provenance: source: owner}
	}
	if document.schema_url == owner {
		// Every selected/defining local binding must be independently
		// rooted in a public catalog index, not only an alias use row.
		for b in bound if !list.Contains(document.registry.attributes, b.localUse) {
			error("local staged binding has no published base: \(b.key)")
		}
	}
}

// A selected or relayed base is not a local declaration. Verify its actual
// same-ID stock refinement before returning the owner-bound snapshot. The
// authored graph and selected route remain the caller's responsibility.
#StagedBaseSnapshot: {
	key:      #StagedBaseKey
	document: #StagedWire
	let symbol = key
	let wire = document
	let lookup = (#StagedWireLookup & {key: symbol, document: wire}).rows
	let base = (lookup & [{...}])[0]
	_alias: {id: key.id, ...}
	if key.kind == "metric" {
		let aliases = [for row in wire.refinements.metrics if row.id == key.id {row}]
		_alias: (aliases & [{name: key.id, ...}])[0]
	}
	if key.kind == "span" {
		let aliases = [for row in wire.refinements.spans if row.id == key.id {row}]
		_alias: (aliases & [{type: key.id, ...}])[0]
	}
	if key.kind == "event" {
		let aliases = [for row in wire.refinements.events if row.id == key.id {row}]
		_alias: (aliases & [{name: key.id, ...}])[0]
	}
	let view = #StagedReadSignal & {key: symbol, row: base, document: wire}
	let aliasView = #StagedReadSignal & {
		key: symbol
		row: {for k, v in _alias if k != "id" {(k): v}}
		document: wire
	}
	if view.owner != aliasView.owner || view.payload != aliasView.payload ||
		view.binding_order != aliasView.binding_order || json.Marshal(view.wire_requirement) != json.Marshal(aliasView.wire_requirement) {
		error("staged same-ID \(key.kind) refinement differs from base: \(key.id)")
	}
	result: {
		owner:                view.owner
		payload:              view.payload
		binding_order:        view.binding_order
		explicit_requirement: view.wire_requirement
		if symbol.kind == "span" || symbol.kind == "event" {refinement_id: _alias.id}
	}
}

#StagedLinearPublicationRoute: {
	graph: #SelectedDependencyGraph
	via:   #DependencyGraphURL
	direct_hop: (graph.observed[via] & [#DependencyGraphURL])[0]
	let edges = graph.observed[direct_hop]
	if len(edges) > 1 {
		error("staged publication expects linear authored routes")
	}
	is_relay: len(edges) == 1
	leaf:     #DependencyGraphURL
	if !is_relay {leaf: direct_hop}
	if is_relay {leaf: edges[0]}
}

#StagedBindSignal: {
	key: #StagedBaseKey
	let symbol = key
	let direct = stagedDependencyGraph.direct
	let offers = [
		for directURL in direct
		let offerWire = _stagedPayloadPackages[directURL]
		let lookup = (#StagedWireLookup & {key: symbol, document: offerWire}).rows
		// A duplicate declaration is never reduced to its first match.
		if len(lookup) != 0 {
			let inputRow = (lookup & [{...}])[0]
			if !(#IsExcluded & {input: inputRow}).value {
				{
					via: directURL
					read: #StagedReadSignal & {key: symbol, row: inputRow, document: offerWire}
				}
			}
		},
	]
	let originalOwners = {for offer in offers {(offer.read.owner): true}}
	let selected = (#BindDependencySymbol & {
		graph: {for k, v in stagedDependencyGraph if k != "original_closure" {(k): v}}
		key: symbol
		input: [for offer in offers {{via: offer.via, original_owner: offer.read.owner}}]
	}).binding
	value: {
		if len(offers) == 0 {error("staged symbol has no direct offer: \(key.id)")}
		if len(originalOwners) > 1 {error("staged symbol has distinct rival owners: \(key.id)")}
		if len(originalOwners) == 1 {
			for offer in offers {
				let origin = _stagedPayloadPackages[offer.read.owner]
				let definingRows = (#StagedWireLookup & {key: symbol, document: origin}).rows
				let inputRow = (definingRows & [{provenance?: _|_, ...}])[0]
				let defining = #StagedReadSignal & {key: symbol, row: inputRow, document: origin}
				if (#IsExcluded & {input: inputRow}).value {
					error("original staged symbol is excluded: \(key.id)")
				}
				if offer.read.payload != defining.payload || offer.read.binding_order != defining.binding_order || json.Marshal(offer.read.wire_requirement) != json.Marshal(defining.wire_requirement) {
					error("staged offer payload differs from defining owner: \(key.id)")
				}
			}
			let package = _stagedPayloadPackages[selected.selected_owner]
			let selectedRows = (#StagedWireLookup & {key: symbol, document: package}).rows
			if len(selectedRows) != 1 {error("selected staged owner has no unique symbol: \(key.id)")}
			if len(selectedRows) == 1 {
				let inputRow = selectedRows[0] & {provenance?: _|_, ...}
				if (#IsExcluded & {input: inputRow}).value {
					error("selected staged symbol is excluded: \(key.id)")
				}
				binding: selected
				payload: (#StagedReadSignal & {key: symbol, row: inputRow, document: package}).payload
			}
		}
	}
}

stagedDependencyPayload: {
	graph: stagedDependencyGraph
	let packageURLs = list.SortStrings([for owner, _ in _stagedPayloadPackages {owner}])
	if packageURLs != graph.original_closure {
		error("staged payload packages must match exact authored closure")
	}
	symbols: [for symbol in stagedDependencySymbols {(#StagedBindSignal & {key: symbol}).value}]
	// Prove both independently decoded header and complete wire witnesses
	// for every owner, even when an old package is not visibly requested.
	for _, package in _stagedPayloadPackages {
		if package.schema_url == "" {error("invalid staged package schema URL")}
	}
}
