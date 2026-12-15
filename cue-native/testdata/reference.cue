@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

// Project the same fields from the upstream resolver's checked-in v2 fixture.
upstream: _
reference: {
	for metric in upstream.registry.metrics {
		(metric.name): {
			name:              metric.name
			instrument:        metric.instrument
			unit:              metric.unit
			stability:         metric.stability
			brief:             metric.brief
			requirement_level: metric.requirement_level
			attributes: {
				for ref in metric.attributes {
					let attr = upstream.attribute_catalog[ref.base]
					(attr.key): {
						type:              attr.type
						stability:         attr.stability
						brief:             attr.brief
						requirement_level: ref.requirement_level
						if attr.note != _|_ {
							note: attr.note
						}
						if attr.examples != _|_ {
							examples: attr.examples
						}
					}
				}
			}
		}
	}
}

parity: true & (output == reference)
