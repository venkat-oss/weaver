@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

// Pure proof for one carrier and its directly pinned original owner. This
// does not authorize publication or turn catalog entries into bare definitions.
#DeepMetricRefinementUse: {
	ref!:   string & !=""
	brief!: string & !=""
}
#DeepMetricRefinementDecl: {
	id!:    string & !=""
	ref!:   string & !=""
	brief!: string & !=""
	attributes?: [#DeepMetricRefinementUse]
}
#DeepMetricRoot: {
	schema_url!:  #DependencyGraphURL
	description!: string
	dependencies!: [
		{schema_url!: #DependencyGraphURL, registry_path!: string},
		{schema_url!: #DependencyGraphURL, registry_path!: string},
	]
}
#DeepMetricAuthoring: {
	file_format!: "definition/2"
	metric_refinements!: [#DeepMetricRefinementDecl, #DeepMetricRefinementDecl]
}

deepMetricRoot:      #DeepMetricRoot
deepMetricAuthoring: #DeepMetricAuthoring

let deepRoot = deepMetricRoot.schema_url
let deepDirect = [for pin in deepMetricRoot.dependencies {pin.schema_url}]
let deepLeaf = ([for owner in deepDirect if stagedDependencyGraph.observed[owner] == [] {owner}] & [#DependencyGraphURL])[0]
let deepCarrier = ([for owner in deepDirect if owner != deepLeaf {owner}] & [#DependencyGraphURL])[0]
let deepObservedEdges = {
	(deepRoot): deepDirect
	(deepCarrier): [deepLeaf]
	(deepLeaf): []
}

deepMetricRefinementProof: {
	if deepMetricAuthoring == _|_ || deepMetricRoot == _|_ {error("unsupported authored metric-refinement input")}
	for k, _ in deepMetricAuthoring if k != "file_format" && k != "metric_refinements" {error("unsupported authored field \(k)")}
	for decl in deepMetricAuthoring.metric_refinements {
		for k, _ in decl if k != "id" && k != "ref" && k != "brief" && k != "attributes" {error("unsupported refinement field \(k)")}
		if decl.attributes != _|_ {
			for field, _ in decl.attributes[0] if field != "ref" && field != "brief" {error("unsupported binding override field \(field)")}
		}
	}
	schema_url: deepRoot & stagedDependencyGraph.root_schema_url
	direct:     deepDirect & stagedDependencyGraph.direct
	observed:   deepObservedEdges & stagedDependencyGraph.observed
	closure: list.SortStrings([deepCarrier, deepLeaf]) & stagedDependencyGraph.closure & stagedDependencyGraph.original_closure
	let declarations = deepMetricAuthoring.metric_refinements
	_order: [for decl in declarations {decl.id}] & list.UniqueItems()
	if len(_order) != 2 {error("two distinct refinement IDs required")}
	metric_refinements: [for decl in declarations {
		let matches = [for owner in deepDirect
			for row in _stagedPayloadPackages[owner].registry.metrics
			if row.name == decl.ref let found = row {{container: owner, row: found}}]
		if len(matches) != 1 {error("missing or competing base metric \(decl.ref)")}
		if len(matches) == 1 {
			let match = matches[0]
			let packet = _stagedPayloadPackages[match.container]
			let physicalDeps = list.Concat([for field, values in packet if field == "dependencies" {values}])
			let provider = _stagedPayloadPackages[deepLeaf]
			let overlay = list.Concat([for field, attrs in decl if field == "attributes" {attrs}])
			if (#IsExcluded & {input: match.row}).value {error("private metric \(decl.ref)")}
			id: decl.id
			base_metric_owner: match.container & (#StagedWireSource & {
				container:    packet.schema_url
				dependencies: physicalDeps
				row:          match.row
			}).owner
			let effects = [for ref in match.row.attributes {
				let link = ref & #StagedWireUse
				if link == _|_ || ref.sampling_relevant != _|_ {error("unsupported metric wire binding")}
				let item = packet.attribute_catalog[link.base]
				let definitionRefs = [for i in provider.registry.attributes
					if provider.attribute_catalog[i].key == item.key {i}]
				let sources = (#StagedWireSource & {
					container:    packet.schema_url
					dependencies: physicalDeps
					row:          item
				}).owner
				if len(definitionRefs) != 1 {error("missing or ambiguous original public attribute \(item.key)")}
				if len(definitionRefs) == 1 {
					let original = provider.attribute_catalog[definitionRefs[0]]
					if original.provenance != _|_ {error("original public definition is not leaf-owned: \(item.key)")}
					if (#IsExcluded & {input: original}).value || (#IsExcluded & {input: item}).value {
						error("private attribute \(item.key)")
					}
					key: item.key
					// Mechanical compatibility with the witnessed original
					// definition, while allowing use-site descriptions.
					if item.type != original.type || item.stability != original.stability {
						error("binding shape disagrees with the public definition: \(item.key)")
					}
					let replace = [for update in overlay if update.ref == item.key {update.brief}]
					value: #ResolvedAttributeUse & {
						for k, v in item if k != "provenance" && k != "key" && (k != "brief" || len(replace) == 0) {(k): v}
						if len(replace) == 1 {brief: replace[0]}
						provenance: source: sources & deepLeaf
						requirement_level: link.requirement_level
					}
				}
			}]
			binding_order: [for b in effects {b.key}] & list.UniqueItems()
			for update in overlay if !list.Contains(binding_order, update.ref) {
				error("refinement override is not a binding: \(update.ref)")
			}
			wire_requirement_explicit: match.row.requirement_level != _|_
			metric: #ResolvedMetric & {
				requirement_level: *"recommended" | #SignalRequirement
				for k, v in match.row if k != "attributes" && k != "provenance" && k != "brief" {(k): v}
				brief: decl.brief
				attributes: {for b in effects {(b.key): b.value}}
			}
		}
	}]
	// This lane exercises both ownership paths, not arbitrary refinement.
	if list.SortStrings([for row in metric_refinements {row.base_metric_owner}]) != closure {
		error("one direct and one carried base metric required")
	}
	publication_admitted: false
}
