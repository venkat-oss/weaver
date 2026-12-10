// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"list"
	"strings"
)

otelSpanMarkdown: {
	namingRecommendationsURL: *"https://opentelemetry.io/docs/specs/semconv/general/naming/#recommendations-for-application-developers" | #OtelDocURL
}

_otelSpanPageNames: {
	for _, span in resolvedRegistry.spans {(strings.Split(span.type, ".")[0]): true}
	for attr, _ in resolvedRegistry.attributes.local {(strings.Split(attr, ".")[0]): true}
}
_otelNamespaceIDs: list.SortStrings([for id, _ in _otelSpanPageNames {id}])

#OtelSpanSummaryRow: {
	input: #ResolvedSpan
	path:  string
	let source = input
	let anchor = (#OtelSignalHeading & {id: source.type}).anchor
	let description = (#OtelTableCell & {input: source.brief}).text
	text: "| [`\(input.type)`](\(path)#\(anchor)) | \(_otelSpanBadges[input.stability]) | \(description) |\n"
}

#OtelNamespacePages: {
	namespace: #OtelNamespace
	let ns = namespace
	let spanIDs = list.SortStrings([
		for id, model in resolvedRegistry.spans if strings.Split(model.type, ".")[0] == ns.id {id},
	])
	let attributeIDs = list.SortStrings([
		for id, _ in resolvedRegistry.attributes.local if strings.Split(id, ".")[0] == ns.id {id},
	])
	let spanOverview = "| Type | Stability | Description |\n| --- | --- | --- |\n"
	let header = (#OtelPageHeader & {template: "namespace_readme"}).text
	let namespaceAttrs = {
		for id in attributeIDs {
			let attr = resolvedRegistry.attributes.local[id]
			(id): {key: id, requirement_level: "recommended", attr}
		}
	}
	let noteLayout = #OtelNumberedAttributes & {ordered: attributeIDs, attributes: namespaceAttrs, scope: ""}
	let attrsTable = strings.Join([for row in noteLayout.rows {row.namespaceRow}], "") + noteLayout.notes
	let readmeSpans = strings.Join([
		if len(spanIDs) > 0 {
			"\n## Spans\n\n" + spanOverview + strings.Join([
				for id in spanIDs {
					(#OtelSpanSummaryRow & {input: resolvedRegistry.spans[id], path: "\(ns.url)/spans.md"}).text
				},
			], "")
		},
	], "")
	let readmeAttributes = strings.Join([
		if len(attributeIDs) > 0 {
			"\n## Attributes\n\n" +
			"Attributes defined in the `\(ns.id)` namespace. Application developers are encouraged to reuse existing attributes; see these [naming recommendations](\(otelSpanMarkdown.namingRecommendationsURL)) regarding attribute selection and naming for custom use cases.\n\n" +
			"| Key | Stability | Value Type | Description | Example Values |\n| --- | --- | --- | --- | --- |\n" +
			attrsTable
		},
	], "")
	readme: header + "# \(ns.title)\n\n" + strings.Join([
		if len(spanIDs) > 0 {"- [Spans](#spans)\n"},
		if len(attributeIDs) > 0 {"- [Attributes](#attributes)\n"},
	], "") + readmeSpans + readmeAttributes
	if len(spanIDs) > 0 {
		let pageHeader = (#OtelPageHeader & {template: "span_namespace"}).text
		let headings = {
			for spanID in spanIDs {
				(spanID): (#OtelSignalHeading & {id: spanID})
			}
		}
		let anchors = [for spanID in spanIDs {headings[spanID].anchor}]
		if (anchors & list.UniqueItems()) == _|_ {
			spans: error("span headings must have unique anchors in namespace \(ns.id)")
		}
		spans: pageHeader + "# \(ns.title) spans\n\n" + spanOverview + strings.Join([
			for id in spanIDs {(#OtelSpanSummaryRow & {input: resolvedRegistry.spans[id], path: ""}).text},
		], "") + "\n" + strings.Join([
			for id in spanIDs {
				let span = resolvedRegistry.spans[id]
				let padding = {
					if len([for key, _ in span.attributes {key}]) == 0 {"\n\n"}
					if len([for key, _ in span.attributes {key}]) > 0 {""}
				}
				"## \(headings[id].text)\n\n" + otelSpanBodies[id] + padding
			},
		], "\n---\n\n")
	}
}

otelSpanPages: {
	if len(resolvedRegistry.metrics)+len(resolvedRegistry.events)+len(resolvedRegistry.entities)+len(_publicAttributeGroups) > 0 {
		index: error("the OTel span Markdown target supports local spans and string or int attributes only")
	}
	if len(registry.span_refinements) > 0 {
		index: error("the OTel span Markdown target does not support refinement pages")
	}
	let header = (#OtelPageHeader & {template: "registry_readme"}).text
	index: "<!--- Hugo front matter used to generate the website version of this page:\nweight: -2\n--->\n\n" +
		header +
		"# Registry\n\n" +
		"This is an automatically generated registry of available semantic conventions.\n\n" +
		"Conventions are organized by namespace. Each namespace documents its spans, metrics,\n" +
		"events, and entities on its own pages. List of all signals and attributes available\n" +
		"in a namespace are also available on the namespace page.\n\n" +
		"Currently, the following namespaces exist:\n\n" + strings.Join([
			for namespaceID in _otelNamespaceIDs {
				let ns = (#OtelNamespace & {id: namespaceID})
				"- [\(ns.title)](\(ns.url)/README.md)\n"
			},
		], "")
	namespaces: {
		for namespaceID in _otelNamespaceIDs {
			let pages = (#OtelNamespacePages & {namespace: {id: namespaceID}})
			(namespaceID): {for key, value in pages if key != "namespace" {(key): value}}
		}
	}
}
