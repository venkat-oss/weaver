// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

actual:   _
expected: _

#Decoded: {
	pkg: _
	// Catalog indices are package-local identities. Compare the rows each use
	// resolves to, not the integers or the producer's catalog ordering.
	#Metrics: {
		metrics: _
		result: [
			for m in metrics {
				{
					for k, v in m if k != "attributes" {(k): v}
					attributes: [
						for a in m.attributes {
							{
								attribute:         pkg.attribute_catalog[a.base]
								requirement_level: a.requirement_level
							}
						},
					]
				}
			},
		]
	}
	result: {
		for k, v in pkg if !list.Contains(["attribute_catalog", "registry", "refinements"], k) {(k): v}
		registry: {
			for k, v in pkg.registry if !list.Contains(["attributes", "metrics"], k) {(k): v}
			attributes: [for i in pkg.registry.attributes {pkg.attribute_catalog[i]}]
			metrics: (#Metrics & {metrics: pkg.registry.metrics}).result
		}
		refinements: {
			for k, v in pkg.refinements if k != "metrics" {(k): v}
			metrics: (#Metrics & {metrics: pkg.refinements.metrics}).result
		}
	}
}

parity: true &
	((#Decoded & {pkg: actual}).result == (#Decoded & {pkg: expected}).result) &
	(len(actual.attribute_catalog) == len(expected.attribute_catalog)) &
	(len([for row in actual.attribute_catalog if !list.Contains(expected.attribute_catalog, row) {row}]) == 0)
