// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"list"
	"strings"
)

_otelMixedMode: true
_enableCompactMetricMarkdown: false

// The stock default view omits deprecated definitions without removing them
// from the resolved registry. The existing per-kind renderers retain their
// separate output contracts.
_otelActiveSpans: {
	for id, span in resolvedRegistry.spans if span.deprecated == _|_ {(id): span}
}
_otelActiveEntities: {
	for id, entity in resolvedRegistry.entities if entity.deprecated == _|_ {(id): entity}
}
_otelActiveAttrNamespaces: {
	for id, attr in resolvedRegistry.attributes.local if attr.deprecated == _|_ {(strings.Split(id, ".")[0]): true}
}
_otelSignalNamespaces: {
	_otelActiveAttrNamespaces
	_otelMetricNamespaces
	_otelEventNamespaces
	for id, _ in _otelActiveSpans {(strings.Split(id, ".")[0]): true}
	for id, _ in _otelActiveEntities {(strings.Split(id, ".")[0]): true}
}

#OtelDocumentedSpan: {
	input: #ResolvedSpan
	let source = input
	let enums = {
		for key, attr in source.attributes if (attr.type & #EnumType) != _|_ {
			let enumKey = key
			(key): (#OtelEntityEnum & {key: enumKey, members: attr.type.members})
		}
	}
	let enumKeys = list.SortStrings([for key, _ in enums {key}])
	if len(enumKeys) > 1 {body: error("multiple OTel span enum tables are unqualified")}
	let rows = {
		for key, attr in source.attributes {
			(key): {
				for field, item in attr if field != "type" {(field): item}
				if (attr.type & #EnumType) == _|_ {type: attr.type}
				if (attr.type & #EnumType) != _|_ {
					type:     "string"
					examples: enums[key].examples
					if attr.examples != _|_ {
						examples: error("explicit examples are unqualified for documented span enum \(key)")
					}
				}
			}
		}
	}
	let table = (#OtelSignalAttributeTable & {
		input:      rows
		tableScope: "span.\(source.type)"
		enumAnchors: {for k, v in enums {(k): v.id}}
	}).text + strings.Join([for key in enumKeys {"\n" + enums[key].text}], "")
	let title = (#OtelSignalHeading & {id: source.type})
	anchor:  title.anchor
	heading: title.text
	body: (#OtelSpanBody & {span: source, renderedAttributes: table}).text
}

#OtelOverview: {
	rows: [string]:   "stable" | "development"
	briefs: [string]: string
	link:  string
	label: "Name" | "Type"
	allowDuplicateAnchors: *false | bool
	let ids = list.SortStrings([for k, _ in rows {k}])
	let anchors = {for id in ids { let key = id, (id): (#OtelSignalHeading & {id: key}).anchor}}
	if !allowDuplicateAnchors if len(ids) > 0 if ([for id in ids {anchors[id]}] & list.UniqueItems()) == _|_ {
		text: error("OTel signal index anchors must be unique")
	}
	text: "| \(label) | Stability | Description |\n| --- | --- | --- |\n" +
		strings.Join([for id in ids {
			let desc = (#OtelTableCell & {input: briefs[id]}).text
			"| [`\(id)`](\(link)#\(anchors[id])) | \(_otelSpanBadges[rows[id]]) | \(desc) |\n"
		}], "")
}

otelMixedPages: {
	for key, memberID in otelAttributeMarkdown.enumFallback {
		let attr = resolvedRegistry.attributes.local[key]
		if attr == _|_ || attr.deprecated != _|_ || (attr.type & #EnumType) == _|_ {
			index: error("mixed OTel Markdown enum fallback requires an active enum: \(key)")
		}
		if attr != _|_ if (attr.type & #EnumType) != _|_ {
			let matches = [for member in attr.type.members if member.id == memberID {member}]
			if len(matches) != 1 {
				index: error("unknown enum fallback member \(memberID) for \(key)")
			}
		}
	}
	if len(registry.span_refinements)+len(registry.metric_refinements)+len(registry.event_refinements)+len(registry.entity_refinements)+len([for owner in resolvedRegistry.dependencies.closure if !list.Contains(_associationProviderPins, owner) {owner}]) > 0 {
		index: error("mixed OTel Markdown supports local base signals and attributes only")
	}
	let nsIDs = list.SortStrings([for id, _ in _otelSignalNamespaces {id}])
	index: (#OtelRegistryReadme & {ids: nsIDs}).text
	namespaces: {for id in nsIDs {
		let NS = id
		let ns = #OtelNamespace & {id: NS}

		let kinds = {
			Entities: {label: "Type", page: "entities.md", items: _otelActiveEntities}
			Events: {label: "Name", page: "events.md", items: _otelDocumentedEvents}
			Metrics: {label: "Name", page: "metrics.md", items: _otelDocumentedMetrics}
			Spans: {label: "Type", page: "spans.md", items: _otelActiveSpans}
		}
		let sections = [for name in ["Entities", "Events", "Metrics", "Spans"]
			let kind = kinds[name]
			let signals = {for id, item in kind.items if strings.Split(id, ".")[0] == ns.id {(id): item}}
			if len(signals) > 0 {
				title:  name
				anchor: strings.ToLower(name)
				let view = #OtelOverview & {
					label: kind.label
					allowDuplicateAnchors: name == "Metrics" && otelMetricMarkdown.allowDuplicateAnchors
					link:  "\(ns.url)/\(kind.page)"
					rows: {for id, item in signals {(id): item.stability}}
					briefs: {for id, item in signals {(id): item.brief}}
				}
				table: view.text
			}]
		let nsID = ns.id
		let spans = [for id in list.SortStrings([for id, _ in _otelActiveSpans if strings.Split(id, ".")[0] == nsID {id}]) {_otelActiveSpans[id]}]
		let hasAttrs = _otelActiveAttrNamespaces[ns.id] != _|_
		(id): {
			"README.md": (#OtelPageHeader & {template: "namespace_readme"}).text +
				"# \(ns.title)\n\n" + strings.Join([for part in sections {"- [\(part.title)](#\(part.anchor))\n"}], "") +
				strings.Join([if hasAttrs {"- [Attributes](#attributes)\n"}], "") +
				strings.Join([for part in sections {"\n## \(part.title)\n\n" + part.table}], "") +
				strings.Join([if hasAttrs {"\n" + (#OtelAttributeNamespacePage & {namespace: {id: nsID}, excludeDeprecated: true}).section}], "")
			if len(spans) > 0 {
				let view = #OtelOverview & {
					label: "Type", link: ""
					rows: {for item in spans {(item.type): item.stability}}
					briefs: {for item in spans {(item.type): item.brief}}
				}
				"spans.md": (#OtelPageHeader & {template: "span_namespace"}).text + "# \(ns.title) spans\n\n" + view.text + "\n" +
					strings.Join([for item in spans {
						let section = #OtelDocumentedSpan & {input: item}
						let pad = strings.Join([if len(item.attributes) == 0 {"\n\n"}], "")
						"## \(section.heading)\n\n" + section.body + pad
					}], "\n---\n\n")
			}
			if otelMetricPages[ns.id] != _|_ {"metrics.md": otelMetricPages[ns.id]}
			if otelEventPages[ns.id] != _|_ {"events.md": otelEventPages[ns.id]}
			if len([for id, _ in _otelActiveEntities if strings.Split(id, ".")[0] == nsID {id}]) > 0 {
				"entities.md": (#OtelEntityPage & {namespace: {id: nsID}, excludeDeprecated: true}).text
			}
		}
	}}
}
