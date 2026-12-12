@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

actual:   _
expected: _

#Normalized: {
	report: _
	result: {
		version:     report.version
		refinements: report.refinements
		registry: {
			for k, v in report.registry if !list.Contains(["metrics", "events", "entities"], k) {(k): v}
			entities: {
				for k, v in report.registry.entities if k != "entity_types" {(k): v}
				entity_types: list.SortStrings(report.registry.entities.entity_types)
			}
			events: {
				for k, v in report.registry.events if k != "event_names" {(k): v}
				event_names: list.SortStrings(report.registry.events.event_names)
			}
			metrics: {
				for k, v in report.registry.metrics if k != "metric_names" {(k): v}
				metric_names: list.SortStrings(report.registry.metrics.metric_names)
			}
		}
	}
}

parity: true & ((#Normalized & {report: actual}).result == (#Normalized & {report: expected}).result)
