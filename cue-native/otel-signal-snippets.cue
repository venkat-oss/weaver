@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"list"
	"strings"
)

_otelSignalSnippetInvalidOptions: len(_otelMetricOptionErrors) > 0
_otelSignalSnippetHasRefinements: len(registry.span_refinements)+len(registry.metric_refinements)+len(registry.event_refinements)+len(registry.entity_refinements) > 0
_otelSignalSnippetAllowed:        !_otelSignalSnippetInvalidOptions && !_otelSignalSnippetHasRefinements

// Family-qualified keys prevent equal names on different signal kinds from
// colliding. All bodies are drawn from the same validated registry.
otelSignalSnippets: {
	// Presentation validation also applies when only snippets are exported.
	if _otelSignalSnippetInvalidOptions {
		authoring_error: error("OTel metric omitEnumTable requires documented enum bindings: \(_otelMetricOptionErrors)")
	}
	if _otelSignalSnippetHasRefinements {
		authoring_error: error("mixed OTel snippets support local base signals only")
	}
	if _otelSignalSnippetAllowed {
		for id, span in resolvedRegistry.spans if span.deprecated == _|_ {
			let current = span
			let section = #OtelDocumentedSpan & {input: current}
			let padding = {if len(span.attributes) == 0 {"\n\n"}, if len(span.attributes) > 0 {"\n"}}
			("span:" + id): (#OtelPackageSnippet & {body: section.body + padding}).text
		}
		for id, body in otelEventSnippets {("event:" + id): body}
		for id, body in otelEntitySnippets {("entity:" + id): body}
		if resolvedRegistry.attribute_groups != _|_ {
			for id, group in resolvedRegistry.attribute_groups
			if group.declaration.visibility == "public" && group.declaration.deprecated == _|_ && len(group.attributes) > 0 {
				("attribute_group:" + id): (#OtelPackageSnippet & {
					body: (#OtelAttributeGroupSnippet & {key: id, input: group}).text
				}).text
			}
		}
		for id, metric in _otelDocumentedMetrics {
			let current = metric
			let row = #OtelMetricPageRow & {metric: current, renderEnums: true}

			// Stock's snippet framing adds no extra blank line without an
			// attribute table. Keep the generated metric page body intact.
			let padding = {if len(metric.attributes) == 0 {""}, if len(metric.attributes) > 0 {"\n"}}
			("metric:" + id): (#OtelPackageSnippet & {body: row.section + padding}).text
		}
	}
}

// Export together so the host sees the bodies and deprecation classification
// from a single CUE evaluation of the same validated registry snapshot.
otelSignalSnippetPlan: {
	snippets: otelSignalSnippets
	// CUE can evaluate independent fields even when another field is
	// bottom. Do not resolve event metadata for a rejected render request.
	if _otelSignalSnippetAllowed {
		deprecatedEvents: [for id, event in resolvedRegistry.events
			for field, _ in event if field == "deprecated" {id},
		]
	}
}

// The namespace pages deliberately omit groups, as stock does; group snippets
// still use the same canonical binding and shared attribute table/enum bodies.
#OtelAttributeGroupSnippet: {
	key: #OtelSpanDocKey
	input: {
		declaration: #AttributeGroup & {visibility: "public"}
		exclusions: [...string]
		attributes: [string]: #ResolvedAttributeUse
	}
	let group = input
	let enums = {
		for name, attr in group.attributes if (attr.type & #EnumType) != _|_ {
			(name): (#OtelDocumentedEnum & {key: name, members: attr.type.members})
		}
	}
	let enumKeys = list.SortStrings([for name, _ in enums {name}])
	let rows = {
		for name, attr in group.attributes {
			(name): {
				for k, v in attr if k != "type" {(k): v}
				if (attr.type & #EnumType) == _|_ {type: attr.type}
				if (attr.type & #EnumType) != _|_ {
					type:     "string"
					examples: enums[name].examples
					if attr.examples != _|_ {
						examples: error("explicit examples are unqualified for documented group enum \(name)")
					}
				}
			}
		}
	}
	let table = (#OtelSignalAttributeTable & {
		input:      rows
		tableScope: "attribute_group.\(key)"
		enumAnchors: {for k, v in enums {(k): v.id}}
	}).text
	let note = strings.Join([for field, value in group.declaration if field == "note" && value != "" {
		"\n\n" + strings.TrimSpace(value)
	}], "")
	text: "**Status:** " + _otelSpanBadges[group.declaration.stability] + "\n\n" +
		strings.TrimSpace(group.declaration.brief) + note + "\n\n**Attribute group:** `" + key + "`\n\n" +
		table + strings.Join([for name in enumKeys {"\n" + enums[name].text}], "") + "\n"
}
