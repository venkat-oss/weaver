@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"list"
	"strings"
)

// Scoped stock documentation projection for active base events. Deprecation
// filtering here is a publication rule, not a mutation of the registry model.
// The exact snippet index can additionally render qualified deprecated cases.
_otelDocumentedEvents: {
	for id, event in resolvedRegistry.events
	let deprecation = [for k, _ in event if k == "deprecated" {
		k...
	}]
	if len(deprecation) == 0 {
		(id): event...
	}
}

#OtelDeprecatedEvent: #ResolvedEvent & {
	provenance?:          _|_
	entity_associations?: []
	deprecated:           #V2Deprecation & {note: #OtelDeprecationText}
	attributes: [string]: {
		type:        "string"
		deprecated?: {reason: "renamed", note: #OtelDeprecationText}
	}
}

// NOTE(cue-fix): the __reclose wrapper below may not be needed: it only closes
// the struct if one of the spread values in it is a closed struct.
_otelExactEvents: __reclose({
	_otelDocumentedEvents...
	for id, event in resolvedRegistry.events
	for field, _ in event if field == "deprecated"
	if (event & #OtelDeprecatedEvent) != _|_ {(id): (event & #OtelDeprecatedEvent)...}
})

#OtelEventBody: {
	event: #ResolvedEvent & {name: #OtelSpanDocKey}
	let current = event
	for field, _ in current {
		if field == "provenance" {
			text: error("unsupported OTel event Markdown field \(field) for \(current.name)")
		}
	}
	let retired = [for field, item in current if field == "deprecated" {
		close((item & {note: #OtelDeprecationText...}))...
	}]
	let labels = {obsoleted: "Obsoleted", renamed: "Renamed", uncategorized: "Uncategorized"}
	let status = strings.Join([
		if len(retired) > 0 {_otelDeprecatedBadge + " "},
		_otelSpanBadges[current.stability],
		for item in retired {"<br>**\(labels[item.reason]):** \(item.note)"},
	], "")
	let table = (#OtelSignalAttributeTable & {
		allowRenamed: len(retired) > 0
		input:        current.attributes
		tableScope:   "event.\(current.name)"
	}).text
	let bodyNote = strings.Join([
		for key, value in current if key == "note" && value != "" {"\n\n\(strings.TrimSpace(value))"},
	], "")
	let associations = (#OtelAssociations & {
		input: [for key, items in current if key == "entity_associations" for item in items {
			close(item)...
		}]
	}).section
	let header = "**Status:** \(status)\n\n" +
		"**Event name:** MUST be `\(current.name)`.\n\n" +
		strings.TrimSpace(current.brief) + bodyNote + "\n\n" +
		"**Requirement Level:** \(_otelSpanRequirements[current.requirement_level].label)" + associations
	text: {
		if table == "" {header + "\n"}
		if table != "" {header + "\n\n" + table}
	}
}

otelEventBodies: {
	for id, current in _otelDocumentedEvents {
		(id): (#OtelEventBody & {
			event: current...
		}).text...
	}
}
otelEventSnippets: {
	for id, event in _otelExactEvents {
		let inputEvent = event
		let attributeKeys = [for key, _ in inputEvent.attributes {
			key...
		}]
		let snippetBody = {
			// The stock snippet dispatcher omits the event header for empty
			// attribute lists; the generated event page still includes it.
			if len(attributeKeys) == 0 {"\n"}
			if len(attributeKeys) > 0 {(#OtelEventBody & {
				event: inputEvent...
			}).text + "\n"}
		}

		(id): (#OtelPackageSnippet & {body: snippetBody}).text...
	}
}

// Pair presentation bodies with all canonical deprecated IDs in one export.
// An unsupported deprecated event still has an ID but no qualified body.
otelEventSnippetPlan: {
	snippets: otelEventSnippets
	deprecatedEvents: [for id, event in resolvedRegistry.events
	for field, _ in event if field == "deprecated" {
		id...
	}]
}

_otelEventNamespaces: {
	for _, event in _otelDocumentedEvents {(strings.Split(event.name, ".")[0]): true}
}

#OtelEventPage: {
	namespace: #OtelNamespace
	let ns = namespace
	let ids = list.SortStrings([
		for id, event in _otelDocumentedEvents if strings.Split(event.name, ".")[0] == ns.id {
			id...
		},
	])
	let headings = {
		for eventID in ids {
			(eventID): (#OtelSignalHeading & {
				id: eventID...
			})...
		}
	}
	let anchors = [for eventID in ids {
		headings[eventID].anchor...
	}]
	if len(ids) > 0 if (anchors & list.UniqueItems()) == _|_ {
		text: error("event headings must have unique anchors in namespace \(ns.id)")
	}
	let pageHeader = (#OtelPageHeader & {template: "event_namespace"}).text
	text: pageHeader + "# \(ns.title) events\n\n" +
		"| Name | Stability | Description |\n| --- | --- | --- |\n" + strings.Join([
		for id in ids {
			let current = _otelDocumentedEvents[id]
			let description = (#OtelTableCell & {
				input: current.brief...
			}).text
			"| [`\(current.name)`](#\(headings[id].anchor)) | \(_otelSpanBadges[current.stability]) | \(description) |\n"
		},
	], "") + "\n" + strings.Join([
		for id in ids {
			let current = _otelDocumentedEvents[id]
			let keys = [for key, _ in current.attributes {
				key...
			}]
			let padding = {if len(keys) == 0 {"\n\n"}, if len(keys) > 0 {""}}
			"## \(headings[id].text)\n\n" + otelEventBodies[id] + padding
		},
	], "\n---\n\n")
}

// A namespace-to-body map; the caller owns creation of known events.md paths.
otelEventPages: {
	for namespaceID, _ in _otelEventNamespaces {
		(namespaceID): (#OtelEventPage & {
			namespace: {
				id: namespaceID...
			}
		}).text...
	}
}
