@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"list"
	"strings"
)

// A fallback identifies an existing enum member. Keep the authored
// annotation canonical; the compatibility overlay may constrain it but
// cannot silently change its meaning.
otelAttributeMarkdown: {
	enumFallback: [#OtelSpanDocKey]: string & !=""
	enumFallback: {
		for key, attr in resolvedRegistry.attributes.local
		for field, annotations in attr if field == "annotations"
		for name, memberID in annotations if name == "enum_fallback" {
			(key): memberID...
		}
	}
}
#OtelAttributeCellExample: {
	value: string
	let S = strings.TrimSpace(value)
	if strings.Contains(S, "\n") {
		let escaped = strings.Replace(strings.Replace(strings.Replace(S, "&", "&amp;", -1), "<", "&lt;", -1), ">", "&gt;", -1)
		text: "<pre>" + strings.Replace(strings.Replace(escaped, "\n", "<br>", -1), "|", "\\|", -1) + "</pre>"
	}
	if !strings.Contains(S, "\n") {
		text: "`\(S & #OtelSpanExample)`"
	}
}
#OtelAttributeDocRow: {
	key:    #OtelSpanDocKey
	input:  #ResolvedAttributeDefinition
	number: int & >=0
	let source = input
	let keyID = key
	let anchor = (#AttributeAnchor & {key: keyID}).id
	anchorIDs:   list.Concat([[anchor], enumAnchors])
	enumAnchors: [...string]
	let badge = _otelSpanBadges[source.stability]
	let description = (#OtelTableCell & {input: source.brief}).text
	let displayKey = (#OtelAttributeDisplay & {key: keyID, type: source.type}).keyLabel
	let note = (#OtelNotePart & {
		label: "Note"
		input: (#OtelAttributeNote & {
			input: {for k, v in source if k == "note" || k == "annotations" {
				(k): v...
			}}
		}).text
	})
	needsFootnote: note.numbered
	let noteID = "note-\(number)"
	let suffix = strings.Join([
		if note.numbered {" [[\(number)]](#\(noteID))"}
		if !note.numbered && note.text != "" {" " + note.text}
	], "")
	if note.numbered {
		number:   >0
		footnote: "<a id=\"\(noteID)\"></a>**[\(number)] `\(displayKey)`:**\(note.separator)\(note.text)\n"
	}
	if !note.numbered {footnote: ""}
	if source.deprecated != _|_ {row: error("deprecated OTel attribute \(key) is unqualified")}
	let isEnum = (source.type & #EnumType) != _|_
	let fallbackIDs = [for name, fallbackID in otelAttributeMarkdown.enumFallback if name == key {
		fallbackID
	}]
	let examples = [for name, example in source if name == "examples" {
		example
	}]
	displayType: string
	exampleText: string
	enumTable:   string
	if isEnum {
		displayType: "string"
		let allMembers = source.type.members
		let active = [for member in allMembers if member.deprecated == _|_ {
			member
		}]
		if len(active) != len(allMembers) || len(active) == 0 {
			row: error("deprecated or empty OTel attribute enum \(key) is unqualified")
		}
		if len(examples) > 0 {row: error("explicit examples for OTel attribute enum \(key) are unqualified")}
		let shown = strings.Join([for item in list.Take(active, 3) {
			(#OtelAttributeCellExample & {
				value: item.value...
			}).text
		}], "; ")
		let fallbackOnly = len(active) == 1 && list.Contains(fallbackIDs, active[0].id)
		if fallbackOnly {
			exampleText: shown + " "
			enumTable:   ""
			enumAnchors: []
		}
		if !fallbackOnly {
			let table = #OtelDocumentedEnum & {
				key:     keyID...
				members: active
			}
			exampleText: shown + " [(see more)](#\(table.id)) "
			enumTable:   table.text...
			enumAnchors: [table.id]
		}
	}
	if !isEnum {
		displayType: ((#OtelAttributeDisplay & {
			key:  keyID...
			type: source.type...
		}).typeLabel &
			("string" | "int" | "boolean" | "string[]"))...
		enumTable:   ""
		enumAnchors: []
		exampleText: strings.Join([for raw in examples {
			let rendered = {
				if displayType == "string[]" && (raw & [...string]) != _|_ {
					[(#OtelAttributeArrayExample & {
						value: raw...
					}).text]
				}
				if displayType == "string[]" && (raw & [...string]) == _|_ {
					[for array in raw {
						(#OtelAttributeArrayExample & {
							value: array...
						}).text
					}]
				}
				if displayType != "string[]" {
					let items = {
						if (raw & [...#ExampleAtom]) == _|_ {[raw]}
						if (raw & [...#ExampleAtom]) != _|_ {
							raw
						}
					}
					[for item in items {
						let textValue = {
							if displayType == "string" {
								item
							}
							if displayType != "string" {"\(item)"}
						}

						(#OtelAttributeCellExample & {value: textValue}).text
					}]
				}
			}
			strings.Join(rendered, "; ") + " "
		}], "")
	}
	row: "| <a id=\"\(anchor)\">`\(displayKey)`</a> | \(badge) | \(displayType) | \(description)\(suffix) | \(exampleText)|\n"
}

#OtelAttributeNamespacePage: {
	namespace: #OtelNamespace
	let ns = namespace
	excludeDeprecated: *false | bool
	let activeOnly = excludeDeprecated
	let ids = list.SortStrings([for id, attr in resolvedRegistry.attributes.local if strings.Split(id, ".")[0] == ns.id if !activeOnly || attr.deprecated == _|_ {
		id
	}])
	let inputs = [for id in ids {
		key:   id
		input: resolvedRegistry.attributes.local[id]
		numbered: (#OtelAttributeDocRow & {
			key:   id...
			input: resolvedRegistry.attributes.local[id]...
		}).needsFootnote
	}]
	let rows = [for i, row in inputs {
		let ordinal = len([for j, earlier in inputs if j < i && earlier.numbered {
			j
		}]) + 1

		(#OtelAttributeDocRow & {
			key:    row.key...
			input:  row.input...
			number: ordinal
		})
	}]
	let notes = strings.Join([for row in rows if row.footnote != "" {
		row.footnote
	}], "\n")

	// Stock renders the tables in attribute-key order, independently of
	// authoring order. Count table-bearing rows before rendering their bodies.
	let enumRows = [for row in rows if len(row.enumAnchors) > 0 {
		row
	}]
	let maxTables = {
		if _otelMixedMode {1}
		if !_otelMixedMode {64}
	}
	let enumSection = {
		if len(enumRows) > maxTables {
			if _otelMixedMode {text: error("multiple OTel attribute enum tables are unqualified")}
			if !_otelMixedMode {text: error("OTel attribute enum table count exceeds \(maxTables) in namespace \(ns.id)")}
		}
		if len(enumRows) <= maxTables {
			let body = strings.Join([for row in enumRows {
				row.enumTable
			}], "\n")

			// New multi-table support shares the 256 KiB generated-plan
			// ceiling used by the fixed generator without changing the
			// admitted singleton or mixed behavior.
			if len(enumRows) >= 2 {
				let anchors = list.Concat([for row in rows {
					row.anchorIDs
				}])
				if (anchors & list.UniqueItems()) == _|_ {
					text: error("OTel attribute table anchors collide in namespace \(ns.id)")
				}
				if len(body) > 262144 {
					text: error("OTel attribute enum tables exceed 256 KiB in namespace \(ns.id)")
				}
			}
			text: body
		}
	}.text
	readme: (#OtelPageHeader & {template: "namespace_readme"}).text + "# \(ns.title)\n\n- [Attributes](#attributes)\n\n" + section
	section: "## Attributes\n\n" +
		"Attributes defined in the `\(ns.id)` namespace. Application developers are encouraged to reuse existing attributes; see these [naming recommendations](\(otelSpanMarkdown.namingRecommendationsURL)) regarding attribute selection and naming for custom use cases.\n\n" +
		"| Key | Stability | Value Type | Description | Example Values |\n| --- | --- | --- | --- | --- |\n" +
		strings.Join([for row in rows {
			row.row
		}], "") + strings.Join([if notes != "" {"\n" + notes}, if enumSection != "" {"\n" + enumSection}], "")
}

_otelAttributeNamespaces: {
	for id, _ in resolvedRegistry.attributes.local {(strings.Split(id, ".")[0]): true}
}
otelAttributePages: {
	if !_otelMixedMode {
		for key, memberID in otelAttributeMarkdown.enumFallback {
			let attr = resolvedRegistry.attributes.local[key]
			if (attr.type & #EnumType) == _|_ {
				index: error("OTel Markdown enum fallback requires an enum: \(key)")
			}
			if (attr.type & #EnumType) != _|_ {
				let matches = [for member in attr.type.members if member.id == memberID {
					member
				}]
				if len(matches) != 1 {
					index: error("unknown enum fallback member \(memberID) for \(key)")
				}
			}
		}
		if len(resolvedRegistry.metrics)+len(resolvedRegistry.events)+len(resolvedRegistry.spans)+len(resolvedRegistry.entities)+len(_publicAttributeGroups) > 0 ||
			len([for _, a in resolvedRegistry.attributes.visible if a.provenance != _|_ {
				a
			}]) > 0 {
			index: error("the OTel attribute Markdown target requires an attribute-only local registry")
		}
		let nsIDs = list.SortStrings([for id, _ in _otelAttributeNamespaces {
			id
		}])

		index: (#OtelRegistryReadme & {ids: nsIDs}).text...
		namespaces: {for nsID in nsIDs {
			(nsID): {
				readme: (#OtelAttributeNamespacePage & {
					namespace: {
						id: nsID...
					}
				}).readme...
			}
		}}
	}
}
