// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"list"
	"strings"
)

// Scoped downstream projection, not an alternative entity model. No upstream
// providers, member deprecation/notes, or template-specific enum annotations.
#OtelEntityEnum: {
	key: #OtelSpanDocKey
	members: [{#EnumMember, value: (#OtelSpanExample & =~"^[a-zA-Z][a-zA-Z0-9_-]*$"), note?: _|_, deprecated?: _|_}, ...{#EnumMember, value: (#OtelSpanExample & =~"^[a-zA-Z][a-zA-Z0-9_-]*$"), note?: _|_, deprecated?: _|_}]
	let values = [for member in members {member.value}]
	_uniqueValues: values & list.UniqueItems()
	if _uniqueValues == _|_ {text: error("duplicate enum values are not supported for \(key)")}
	let enumKey = key
	id: (#AttributeAnchor & {key: enumKey}).id + "-values"
	examples: list.Take(values, 3)
	let byValue = {for member in members {(member.value): member}}
	text: "<a id=\"\(id)\"></a>\n\n" +
		"`\(key)` has the following list of well-known values. If one of them applies, then the respective value MUST be used; otherwise, a custom value MAY be used.\n\n" +
		"| Value | Description | Stability |\n| --- | --- | --- |\n" +
		strings.Join([for value in list.SortStrings(values) {
			let member = byValue[value]
			let briefs = [for k, v in member if k == "brief" && v != "" {v}]
			let description = {if len(briefs) == 1 {briefs[0]}, if len(briefs) == 0 {member.id}}
			"| `\(value)` | \((#OtelTableCell & {input: description}).text) | \(_otelSpanBadges[member.stability]) |\n"
		}], "")
}

#OtelEntitySection: {
	input: #ResolvedEntity & {type: #OtelSpanDocKey}
	let entity = input
	let identityKeys = [for attr in entity.identity {attr.key}]
	let descriptionKeys = [for key, _ in entity.description {key}]
	let keys = list.Concat([identityKeys, descriptionKeys])
	if (keys & list.UniqueItems()) == _|_ {
		body: error("duplicate identity/description keys are not supported for \(entity.type)")
	}
	let entityAttrs = {
		for attr in entity.identity {(attr.key): {for k, v in attr {(k): v}, requirement_level: "required"}}
		for k, attr in entity.description {(k): {key: k, attr}}
	}
	for name, attr in entityAttrs for field, _ in attr if field == "provenance" {
		body: error("upstream OTel entity attribute \(name) is outside the qualified projection")
	}
	let enums = {
		for k, attr in entityAttrs if (attr.type & #EnumType) != _|_ {
			(k): (#OtelEntityEnum & {key: k, members: attr.type.members})
		}
	}

	// Convert only the presentation row, never the canonical attribute or bound type.
	let rows = {
		for k, attr in entityAttrs {
			(k): {
				for field, item in attr if field != "type" {(field): item}
				if (attr.type & #EnumType) == _|_ {type: attr.type}
				if (attr.type & #EnumType) != _|_ {
					type:     "string"
					examples: enums[k].examples
					for field, _ in attr if field == "examples" || field == "deprecated" {
						examples: error("explicit examples and deprecation are unqualified for OTel entity enum \(k)")
					}
				}
			}
		}
	}
	let sortedKeys = list.Concat([list.SortStrings(identityKeys), list.Sort(descriptionKeys, {
		x: string
		y: string
		let a = (#OtelSpanAttribute & {attribute: rows[x]}).position
		let b = (#OtelSpanAttribute & {attribute: rows[y]}).position
		less: a < b || (a == b && x < y)
	})])
	let layout = #OtelNumberedAttributes & {ordered: sortedKeys, attributes: rows, scope: "entity.\(entity.type)", allowRenamed: true}
	let depr = [for k, v in entity if k == "deprecated" {v & {reason: "renamed" | "obsoleted", note: #OtelDeprecationText}}]
	let labels = {renamed: "Renamed", obsoleted: "Obsoleted"}
	current: len(depr) == 0
	badge: strings.Join([if len(depr) > 0 {_otelDeprecatedBadge}, _otelSpanBadges[entity.stability]], " ")
	deprecation: strings.Join([for d in depr {"<br>**\(labels[d.reason]):** \(d.note)"}], "")
	let bodyNote = strings.Join([for k, v in entity if k == "note" && v != "" {"\n\n" + strings.TrimSpace(v)}], "")
	let enumKeys = list.SortStrings([for k, _ in enums {k}])
	if len(enumKeys) > 1 {body: error("multiple OTel entity enum tables are unqualified")}
	let enumTables = strings.Join([for k in enumKeys {enums[k].text}], "\n")
	body: "**Status:** \(badge)\(deprecation)\n\n" +
		strings.TrimSpace(entity.brief) + bodyNote + "\n\n" +
		"**Type:** `\(entity.type)`\n\n" +
		"**Requirement Level:** \(_otelSpanRequirements[entity.requirement_level].label)\n\n" +
		"**Attributes:**\n\n" +
		"| Role | Key | Stability | [Requirement Level](\(otelSpanMarkdown.requirementURL)) | Value Type | Description | Example Values |\n" +
		"| --- | --- | --- | --- | --- | --- | --- |\n" +
		strings.Join([for i, row in layout.rows {
			let key = sortedKeys[i]
			let role = {if i < len(identityKeys) {"Identity"}, if i >= len(identityKeys) {"Description"}}
			let cell = strings.TrimPrefix(row.row, "| ")
			let content = {
				if !list.Contains(enumKeys, key) {cell}
				if list.Contains(enumKeys, key) {
					strings.TrimSuffix(cell, "|\n") + "[(see more)](#\(enums[key].id)) |\n"
				}
			}
			"| \(role) | \(content)"
		}], "") + layout.notes + strings.Join([if enumTables != "" {"\n" + enumTables}], "")
}

#OtelEntityPage: {
	namespace: #OtelNamespace
	let ns = namespace
	excludeDeprecated: *false | bool
	let activeOnly = excludeDeprecated
	let entities = {
		for id, entity in resolvedRegistry.entities if strings.Split(id, ".")[0] == ns.id if !activeOnly || entity.deprecated == _|_ {
			(id): {
				let signalID = id
				let title = (#OtelSignalHeading & {id: signalID})
				heading: title.text
				anchor:  title.anchor
				brief: (#OtelTableCell & {input: entity.brief}).text
				section: (#OtelEntitySection & {input: entity})
			}
		}
	}
	let ids = list.SortStrings([for id, _ in entities {id}])
	let active = [for id in ids if entities[id].section.current {id}]
	let deprecated = [for id in ids if !entities[id].section.current {id}]

	// Only check concrete namespaces; an empty registry still has no pages.
	if len(ids) > 0 if len(active) == 0 {text: error("deprecated-only OTel entity namespace is unqualified")}
	let anchors = [for id in ids {entities[id].anchor}]
	if len(ids) > 0 if (anchors & list.UniqueItems()) == _|_ {text: error("entity Markdown headings must have unique anchors")}
	let tableHeading = "| Type | Stability | Description |\n| --- | --- | --- |\n"
	let rows = {for id in ids {
		let row = entities[id]
		(id): "| [`\(id)`](#\(row.anchor)) | \(row.section.badge) | \(row.brief)\(row.section.deprecation) |\n"
	}}
	text: "<!-- NOTE: THIS FILE IS AUTOGENERATED. DO NOT EDIT BY HAND. -->\n" +
		"<!-- see templates/docs/markdown/entity_namespace.md.j2 -->\n\n" +
		"# \(ns.title) entities\n\n" +
		strings.Join([if len(active) > 0 {
			tableHeading + strings.Join([for id in active {rows[id]}], "") + "\n" +
			strings.Join([for id in active {"## \(entities[id].heading)\n\n" + entities[id].section.body}], "\n---\n\n")
		}], "") + strings.Join([if len(deprecated) > 0 {
			"\n## Deprecated\n\n" + tableHeading + strings.Join([for id in deprecated {rows[id]}], "") + "\n" +
			strings.Join([for id in deprecated {"### \(entities[id].heading)\n\n" + entities[id].section.body}], "\n---\n\n")
		}], "")
}

_otelEntityNamespaces: {
	for id, _ in resolvedRegistry.entities {(strings.Split(id, ".")[0]): true}
}
otelEntityPages: {
	if !_otelMixedMode {
		for nsID, _ in _otelEntityNamespaces {
			(nsID): (#OtelEntityPage & {namespace: {id: nsID}}).text
		}
	}
}
