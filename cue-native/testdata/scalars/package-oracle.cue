@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

actual:   _
expected: _

#Decoded: {
	pkg: _
	// Catalog indices are package-local identities. Compare the rows each use
	// resolves to, not the integers or the producer's catalog ordering.
	#Uses: {
		refs: [...]
		value: [
			for a in refs {
				attribute: pkg.attribute_catalog[a.base]
				for key, value in a if key != "base" {(key): value}
			},
		]
	}
	#Signals: {
		signals: _
		result: [
			for m in signals {
				for k, v in m if k != "attributes" && k != "links" {(k): v}
				for k, items in m if k == "attributes" {
					attributes: (#Uses & {refs: items}).value
				}
				for k, entries in m if k == "links" {
					links: [
						for link in entries {
							for field, val in link if field != "attributes" {(field): val}
							for field, items in link if field == "attributes" {
								attributes: (#Uses & {refs: items}).value
							}
						},
					]
				}
			},
		]
	}

	#Entities: {
		entities: [...]
		result: [
			for entity in entities {
				{
					for k, v in entity if k != "identity" && k != "description" {(k): v}
					identity: [for i in entity.identity {pkg.attribute_catalog[i]}]
					for k, refs in entity if k == "description" {
						description: [
							for a in refs {
								{
									attribute:         pkg.attribute_catalog[a.base]
									requirement_level: a.requirement_level
								}
							},
						]
					}
				}
			},
		]
	}
	result: {
		for k, v in pkg if !list.Contains(["attribute_catalog", "registry", "refinements"], k) {(k): v}
		registry: {
			for k, v in pkg.registry if !list.Contains(["attributes", "attribute_groups", "metrics", "spans", "events", "entities"], k) {(k): v}
			attributes: [for i in pkg.registry.attributes {pkg.attribute_catalog[i]}]
			attribute_groups: (#Signals & {signals: pkg.registry.attribute_groups}).result
			metrics: (#Signals & {signals: pkg.registry.metrics}).result
			spans: (#Signals & {signals: pkg.registry.spans}).result
			events: (#Signals & {signals: pkg.registry.events}).result
			entities: (#Entities & {entities: pkg.registry.entities}).result
		}
		refinements: {
			for k, v in pkg.refinements if !list.Contains(["metrics", "spans", "events", "entities"], k) {(k): v}
			metrics: (#Signals & {signals: pkg.refinements.metrics}).result
			spans: (#Signals & {signals: pkg.refinements.spans}).result
			events: (#Signals & {signals: pkg.refinements.events}).result
			entities: (#Entities & {entities: pkg.refinements.entities}).result
		}
	}
}

parity: true &
	((#Decoded & {pkg: actual}).result == (#Decoded & {pkg: expected}).result) &
	(len(actual.attribute_catalog) == len(expected.attribute_catalog)) &
	(len([for row in actual.attribute_catalog if !list.Contains(expected.attribute_catalog, row) {row}]) == 0)
