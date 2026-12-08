// SPDX-License-Identifier: Apache-2.0

package registry

// The bounded metric view for policies and generators, not the publication wire schema.
materialized: {
	metrics: [
		for metricName, m in output {
			{
				name:              metricName
				instrument:        m.instrument
				unit:              m.unit
				stability:         m.stability
				brief:             m.brief
				requirement_level: m.requirement_level
				attributes: [for attributeKey, a in m.attributes {{key: attributeKey, a}}]
			}
		},
	]
}
