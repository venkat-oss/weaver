@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0
package registry

import "strings"

// Exactly one authored span, no dependency or external entity, and no
// template/host dispatch. List traversal matches the pinned stock template.
#LocalIdentityLine: {
	input: #ResolvedAssociation
	depth: int & >=1
	let indent = strings.Repeat("  ", depth)
	let childDepth = depth + 1
	if input.type != _|_ {
		if input.provenance != _|_ {
			error("entity generation requires local identity")
		}
		lookup: {
			if resolvedRegistry.entities[input.type] != _|_ {item: resolvedRegistry.entities[input.type]}
			if resolvedRegistry.entities[input.type] == _|_ {item: resolvedRegistry.refinements.entities[input.type].resolved}
		}
		text: "\n\(indent)entity: \(lookup.item.type)\n\(indent)defined in: this registry\n\(indent)identity: \(strings.Join([for attribute in lookup.item.identity {attribute.key}], ", "))"
	}
	for op, children in input if op == "one_of" || op == "all_of" {
		text: "\n\(indent)\(op):" + strings.Join([
			for child in children {(#LocalIdentityLine & {input: child, depth: childDepth}).text},
		], "")
	}
}

localEntityIdentity: {
	if len(resolvedRegistry.dependencies.direct) != 0 || len(resolvedRegistry.dependencies.closure) != 0 || len(resolvedRegistry.external_entities) != 0 {
		error("entity generation requires a dependency-free local snapshot")
	}
	if len(materialized.spans) != 1 || len(resolvedRegistry.refinements.spans) != 0 {
		error("entity generation requires exactly one base span")
	}
	for span in materialized.spans {
		text: "\nspan: \(span.type)" + strings.Join([
			for key, associated in span if key == "entity_associations"
			for association in associated {(#LocalIdentityLine & {input: association, depth: 1}).text},
		], "") + "\n"
	}
}
