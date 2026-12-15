@version(v0.18.0)

// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"list"
	"strings"
)

// Opt in to attribute links on span reference blocks. Map only exact schema
// URLs and never substitute a different version when the owner is unmapped.
markdownLinks?: {
	registryRoot: *"" | (string & =~"^(/[a-zA-Z0-9_~-][a-zA-Z0-9._~-]*)*$")
	upstream: [=~"^https?://[^[:space:]]+/[0-9]+\\.[0-9]+\\.[0-9]+$"]: string & =~"^https?://[a-zA-Z0-9.:-]+([/#?a-zA-Z0-9._~%+=&-]|\\{namespace\\})*$"
}

#AttributeAnchor: {
	key:       #MarkdownAttributeKey
	namespace: strings.Split(key, ".")[0]
	// Keep underscores distinct from dots to avoid colliding anchors.
	id: strings.Replace(key, ".", "-", -1)
}

#AttributeDocLink: {
	_href:     string
	attribute: {key: #MarkdownAttributeKey, ...}
	anchor:    #AttributeAnchor & {key: attribute.key}
	text:      "`\(attribute.key)`"
	if attribute.provenance == _|_ {
		_href: "\(markdownLinks.registryRoot)/attributes/\(anchor.namespace).md#\(anchor.id)"
	}
	if attribute.provenance != _|_ {
		_owner: attribute.provenance.source & #SchemaURL
		_mapping: [for url, template in markdownLinks.upstream if url == _owner {
			template...
		}]
		if len(_mapping) == 0 {_href: ""}
		if len(_mapping) == 1 {
			_href: strings.Replace(_mapping[0], "{namespace}", anchor.namespace, -1) & !~"[{}]"
		}
	}
	if _href == "" {row: "- \(text)\n"}
	if _href != "" {row: "- [\(text)](\(_href))\n"}
}

markdownSpanIDs: [
	for span in materialized.spans if markdownLinks != _|_ {
		{
			type: span.type & #MarkdownAttributeKey
			attributes: [for attr in span.attributes {
				(attr.key & #MarkdownAttributeKey)...
			}]
		}
	},
]

spanReferenceSnippets: {
	if markdownLinks != _|_ {
		for span in materialized.spans {
			let attrs = {for attr in span.attributes {
				(attr.key): attr...
			}}
			let keys = list.SortStrings([for k, _ in attrs {
				k...
			}])
			("registry.spans." + span.type): "### `\(span.type)` attributes\n\n" + strings.Join([
				for key in keys {
					(#AttributeDocLink & {
						attribute: attrs[key]...
					}).row...
				},
			], "")
		}
	}
}

registrySnippets: metricSnippets & spanReferenceSnippets
