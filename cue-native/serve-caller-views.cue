// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

#ServeCallerView: {
	source!:    "event-summary"
	stability!: "development" | "stable"
} | {
	source!:     "metric-inventory"
	instrument!: #Instrument
	stability!:  "development" | "stable"
} | {
	source!:    "span-summary"
	kind!:      #SpanKind
	stability!: "development" | "stable"
} | {
	source!:    "entity-identity-summary"
	stability!: "development" | "stable"
}

_serveCallerViews: [string]: #ServeCallerView

serveCallerViewResults: close({
	for name, spec in _serveCallerViews if spec.source == "event-summary" {
		(name): [
			for row in serveBrowseSnapshot.projections.event_summary
			if row.stability == spec.stability {row},
		] & list.MaxItems(50)
	}
	for name, spec in _serveCallerViews if spec.source == "metric-inventory" {
		(name): [
			for row in serveBrowseSnapshot.projections.metric_inventory
			if row.instrument == spec.instrument && row.stability == spec.stability {row},
		] & list.MaxItems(50)
	}
	for name, spec in _serveCallerViews if spec.source == "span-summary" {
		(name): [
			for spanType in list.SortStrings([for key, _ in resolvedRegistry.spans {key}])
			let span = resolvedRegistry.spans[spanType]
			if span.kind == spec.kind && span.stability == spec.stability {
				kind:      span.kind
				stability: span.stability
				type:      spanType
			},
		] & list.MaxItems(50)
	}
	for name, spec in _serveCallerViews if spec.source == "entity-identity-summary" {
		(name): [
			for entityType in list.SortStrings([for key, _ in resolvedRegistry.entities {key}])
			let entity = resolvedRegistry.entities[entityType]
			if !(#IsExcluded & {input: entity}).value && entity.stability == spec.stability {
				identity_keys: list.SortStrings([for attribute in entity.identity {attribute.key}]) & list.MaxItems(32)
				stability: entity.stability
				type:      entityType
			},
		] & list.MaxItems(50)
	}
})
