@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"list"
	"strings"
)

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
} | {
	source!:    "attribute-key-inventory"
	namespace!: string & =~"^[a-z][a-z0-9_]{0,31}$"
	stability!: "development" | "stable"
} | {
	source!:    "event-required-keys"
	stability!: "development" | "stable"
	namespace!: string & =~"^[a-z][a-z0-9_]{0,31}$"
} | {
	source!:    "span-sampling-keys"
	kind!:      #SpanKind
	stability!: "development" | "stable"
} | {
	source!:        "metrics-requiring-attribute"
	attribute_key!: string & =~"^[a-z][a-z0-9_]*(\\.[a-z][a-z0-9_]*)*$" & strings.MaxRunes(256)
	stability!:     "development" | "stable"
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
	for name, spec in _serveCallerViews if spec.source == "attribute-key-inventory" {
		(name): [
			for attributeKey in list.SortStrings([for key, _ in resolvedRegistry.attributes.local {key}])
			let attribute = resolvedRegistry.attributes.local[attributeKey]
			if strings.HasPrefix(attributeKey, spec.namespace+".") && attribute.stability == spec.stability &&
				!(#IsExcluded & {input: attribute}).value {
				key:       attributeKey
				stability: attribute.stability
			},
		] & list.MaxItems(50)
	}
	for name, spec in _serveCallerViews if spec.source == "event-required-keys" {
		(name): [
			for eventName in list.SortStrings([for key, _ in resolvedRegistry.events {key}])
			let event = resolvedRegistry.events[eventName]
			if strings.HasPrefix(eventName, spec.namespace+".") && event.stability == spec.stability &&
				!(#IsExcluded & {input: event}).value {
				name: eventName
				required_attributes: list.SortStrings([
					for key, binding in event.attributes if binding.requirement_level == "required" {key},
				]) & list.MaxItems(32)
				stability: event.stability
			},
		] & list.MaxItems(50)
	}
	for name, spec in _serveCallerViews if spec.source == "span-sampling-keys" {
		(name): [
			for spanType in list.SortStrings([for key, _ in resolvedRegistry.spans {key}])
			let span = resolvedRegistry.spans[spanType]
			if span.kind == spec.kind && span.stability == spec.stability {
				kind: span.kind
				sampling_keys: list.SortStrings([
					for key, binding in span.attributes
					for field, flag in binding if field == "sampling_relevant"
					if flag == true {key},
				]) & list.MaxItems(32)
				stability: span.stability
				type:      spanType
			},
		] & list.MaxItems(50)
	}
	for name, spec in _serveCallerViews if spec.source == "metrics-requiring-attribute" {
		(name): [
			for row in serveBrowseSnapshot.projections.metric_inventory
			let metric = resolvedRegistry.metrics[row.name]
			if row.stability == spec.stability && list.Contains(row.required_attributes, spec.attribute_key) &&
				!(#IsExcluded & {input: metric}).value {
				instrument: row.instrument
				name:       row.name
				stability:  row.stability
				unit:       row.unit
			},
		] & list.MaxItems(50)
	}
})
