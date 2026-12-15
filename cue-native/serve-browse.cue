@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

// The wire and browse views are computed from one policy-validated snapshot.
// Named browsable inventories are ordered by their canonical identifiers.
#ServeBrowseProjections: {
	schema_url: string
	event_summary: [...{
		name:      string
		stability: #V2SignalStability
	}]
	metric_inventory: [...{
		name:       string
		instrument: #Instrument
		unit:       string
		stability:  #V2SignalStability
		required_attributes: [...string]
	}]
}

serveBrowseSnapshot: {
	wire: publicationArtifacts.resolved
	projections: #ServeBrowseProjections & {
		schema_url: resolvedRegistry.publication.schema_url
		event_summary: [
			for eventName in list.SortStrings([for key, _ in resolvedRegistry.events {key}]) {
				name:      eventName
				stability: resolvedRegistry.events[eventName].stability
			},
		]
		metric_inventory: [
			for metricName in list.SortStrings([for key, _ in resolvedRegistry.metrics {key}]) {
				let metric = resolvedRegistry.metrics[metricName]
				name:       metricName
				instrument: metric.instrument
				unit:       metric.unit
				stability:  metric.stability
				required_attributes: list.SortStrings([
					for key, attribute in metric.attributes
					if attribute.requirement_level == "required" {
						key
					},
				])
			},
		]
	}
}
