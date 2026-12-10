// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

// The wire and browse views are computed from one policy-validated snapshot.
// Stable sorting is part of the named event-summary contract.
#ServeBrowseProjections: {
	schema_url: string
	event_summary: [...{
		name:      string
		stability: #V2SignalStability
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
	}
}
