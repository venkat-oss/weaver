@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"list"
	"strings"
)

#MarkdownAttributeKey: string & =~"^[a-z][a-z0-9]*(\\.[a-z][a-z0-9_]*)*$"
markdownAttributeKeys: [for key, _ in resolvedRegistry.attributes.local {
	(key & #MarkdownAttributeKey)...
}]

_markdownAttributeGroups: {
	for key, attr in resolvedRegistry.attributes.local {
		let name = key & #MarkdownAttributeKey
		let root = strings.Split(name, ".")[0]
		if markdownLinks == _|_ {(root): (name): "- `\(name)` - \(attr.brief)\n"}
		if markdownLinks != _|_ {
			let anchor = (#AttributeAnchor & {key: name...}).id
			(root): (name): "- <a id=\"\(anchor)\">`\(name)`</a> - \(attr.brief)\n"
		}
	}
}

#MarkdownIndexSection: {
	title: string
	rows:  {[string]: string}
	_keys: list.SortStrings([for key, _ in rows {
		key...
	}])
	text: "## \(title)\n" + strings.Join([for key in _keys {"\n- `\(key)`: \(rows[key])\n"}], "")
}

// Match the three outputs of the pinned v2_forge Markdown target for the
// supported registry model. Render the same public group view as other consumers.
_markdownAttributeGroupRows: {
	for field, groups in materialized if field == "attribute_groups" {
		for group in groups {
			(group.id): group.brief...
		}
	}
}

registryMarkdown: {
	attributes: {
		for root, rows in _markdownAttributeGroups {
			let keys = list.SortStrings([for key, _ in rows {
				key...
			}])
			(root): "# \(root) Attributes\n\n\n" + strings.Join([for key in keys {
				rows[key]...
			}], "\n")
		}
	}
	metrics: metricMarkdown
	_spanKeys: list.SortStrings([for key, _ in spanReferenceSnippets {
		key...
	}])
	_spanBlocks: strings.Join([for key in _spanKeys {
		spanReferenceSnippets[key]...
	}], "\n")
	_appendix: string
	if len(_spanKeys) == 0 {_appendix: ""}
	if len(_spanKeys) > 0 {
		_appendix: "\n" + _spanBlocks
	}
	index: "# Registry\n\n" + strings.Join([
		(#MarkdownIndexSection & {title: "Attributes", rows: {for key, attr in resolvedRegistry.attributes.local {
			(key): attr.brief...
		}}}).text,
		(#MarkdownIndexSection & {title: "Attribute Groups", rows: _markdownAttributeGroupRows}).text,
		(#MarkdownIndexSection & {title: "Events", rows: {for event in materialized.events {
			(event.name): event.brief...
		}}}).text,
		(#MarkdownIndexSection & {title: "Entities", rows: {for entity in materialized.entities {
			(entity.type): entity.brief...
		}}}).text,
		(#MarkdownIndexSection & {title: "Metrics", rows: {for metric in materialized.metrics {
			(metric.name): metric.brief...
		}}}).text,
		(#MarkdownIndexSection & {title: "Spans", rows: {for span in materialized.spans {
			(span.type): span.brief...
		}}}).text,
	], "\n") + _appendix
}
