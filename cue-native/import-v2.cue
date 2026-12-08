// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

// Keep source declarations in lists until their identities have been checked.
// CUE unifies identical values at a field, but Weaver rejects duplicate source
// definitions even when their values agree.
#SourceAttribute: {
	#Attribute
	key: string & !=""
}
#SourceReference: {
	#Reference
	ref: string & !=""
}
#SourceMetric: {
	name:               string & !=""
	instrument:         #Instrument
	unit:               string & !=""
	stability:          "stable" | "development"
	brief:              string & !=""
	requirement_level?: #SignalRequirement
	attributes: *[] | [...#SourceReference]
}

source: close({
	file_format: "definition/2"
	attributes: *[] | [...#SourceAttribute]
	metrics: [...#SourceMetric]
})

_attributeKeys: [for a in source.attributes {a.key}] & list.UniqueItems()
_metricNames: [for m in source.metrics {m.name}] & list.UniqueItems()
_refKeys: {
	for i, m in source.metrics {
		("\(i)"): [for a in m.attributes {a.ref}] & list.UniqueItems()
	}
}

registry: {
	attributes: {
		for i, k in _attributeKeys {
			let a = source.attributes[i]
			(k): {
				type:      a.type
				stability: a.stability
				brief:     a.brief
				if a.note != _|_ {note: a.note}
				if a.examples != _|_ {examples: a.examples}
			}
		}
	}
	metrics: {
		for i, n in _metricNames {
			let m = source.metrics[i]
			(n): {
				instrument: m.instrument
				unit:       m.unit
				stability:  m.stability
				brief:      m.brief
				if m.requirement_level != _|_ {requirement_level: m.requirement_level}
				attributes: {
					for j, k in _refKeys["\(i)"] {
						let a = m.attributes[j]
						(k): {
							requirement_level: a.requirement_level
							if a.note != _|_ {note: a.note}
							if a.examples != _|_ {examples: a.examples}
						}
					}
				}
			}
		}
	}
}
