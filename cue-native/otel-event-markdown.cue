// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"list"
	"strings"
)

// Scoped stock documentation projection for active base events. Deprecation
// filtering here is a publication rule, not a mutation of the registry model.
// Stock can render explicitly selected deprecated events in snippets; this
// limited snippet map intentionally makes no claim about those lookups.
_otelDocumentedEvents: {
	for id, event in resolvedRegistry.events
	let deprecation = [for k, _ in event if k == "deprecated" {k}]
	if len(deprecation) == 0 {(id): event}
}

#OtelEventBody: {
	event: #ResolvedEvent & {name: #OtelSpanDocKey}
	let current = event
	for field, value in current {
		if field == "entity_associations" if len(value) > 0 {
			text: error("unsupported OTel event entity associations for \(current.name)")
		}
		if field == "provenance" || field == "deprecated" {
			text: error("unsupported OTel event Markdown field \(field) for \(current.name)")
		}
	}
	let table = (#OtelSignalAttributeTable & {
		input:      current.attributes
		tableScope: "event.\(current.name)"
	}).text
	let note = strings.Join([
		for key, value in current if key == "note" && value != "" {"\n\n\(strings.TrimSpace(value))"},
	], "")
	let header = "**Status:** \(_otelSpanBadges[current.stability])\n\n" +
	"**Event name:** MUST be `\(current.name)`.\n\n" +
	strings.TrimSpace(current.brief) + note + "\n\n" +
	"**Requirement Level:** \(_otelSpanRequirements[current.requirement_level].label)"
	text: {
		if table == "" {header + "\n"}
		if table != "" {header + "\n\n" + table}
	}
}

otelEventBodies: {
	for id, current in _otelDocumentedEvents {
		(id): (#OtelEventBody & {event: current}).text
	}
}
otelEventSnippets: {
	for id, event in _otelDocumentedEvents {
		let attributeKeys = [for key, _ in event.attributes {key}]
		let snippetBody = {
			// The stock snippet dispatcher omits the event header for empty
			// attribute lists; the generated event page still includes it.
			if len(attributeKeys) == 0 {"\n"}
			if len(attributeKeys) > 0 {otelEventBodies[id] + "\n"}
		}
		(id): (#OtelPackageSnippet & {body: snippetBody}).text
	}
}

_otelEventNamespaces: {
	for _, event in _otelDocumentedEvents {(strings.Split(event.name, ".")[0]): true}
}

#OtelEventPage: {
	namespace: #OtelNamespace
	let ns = namespace
	let ids = list.SortStrings([
		for id, event in _otelDocumentedEvents if strings.Split(event.name, ".")[0] == ns.id {id},
	])
	let headings = {
		for eventID in ids {(eventID): (#OtelSignalHeading & {id: eventID})}
	}
	let anchors = [for eventID in ids {headings[eventID].anchor}]
	if len(ids) > 0 if (anchors & list.UniqueItems()) == _|_ {
		text: error("event headings must have unique anchors in namespace \(ns.id)")
	}
	let pageHeader = (#OtelPageHeader & {template: "event_namespace"}).text
	text: pageHeader + "# \(ns.title) events\n\n" +
		"| Name | Stability | Description |\n| --- | --- | --- |\n" + strings.Join([
			for id in ids {
				let current = _otelDocumentedEvents[id]
				let description = (#OtelTableCell & {input: current.brief}).text
				"| [`\(current.name)`](#\(headings[id].anchor)) | \(_otelSpanBadges[current.stability]) | \(description) |\n"
			},
		], "") + "\n" + strings.Join([
			for id in ids {
				let current = _otelDocumentedEvents[id]
				let keys = [for key, _ in current.attributes {key}]
				let padding = {if len(keys) == 0 {"\n\n"}, if len(keys) > 0 {""}}
				"## \(headings[id].text)\n\n" + otelEventBodies[id] + padding
			},
		], "\n---\n\n")
}

// A namespace-to-body map; the caller owns creation of known events.md paths.
otelEventPages: {
	for namespaceID, _ in _otelEventNamespaces {
		(namespaceID): (#OtelEventPage & {namespace: {id: namespaceID}}).text
	}
}
