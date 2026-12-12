@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"list"
	"strings"
)

// Stock markdown.omit_enum_table is display metadata. The canonical
// attribute use remains enum-typed and retains its resolved examples.
otelMetricMarkdown: {
	// Exact stock mode retains duplicate overview slugs; footnote IDs still use full names.
	allowDuplicateAnchors: *false | bool
	omitEnumTable: [#OtelSpanDocKey]: [#OtelSpanDocKey]: true
}

_otelDocumentedMetrics: {
	for id, metric in resolvedRegistry.metrics if metric.deprecated == _|_ {(id): metric}
}

#OtelMetricAttribute: {
	input:       #ResolvedAttributeUse
	omit:        bool
	renderTable: bool
	enumExamples: [...string]
	let use = input
	let enum = (use.type & #EnumType) != _|_
	attribute: {
		for key, value in use if key != "type" && !(key == "examples" && renderTable) {(key): value}
		if renderTable {
			type:     "string"
			examples: enumExamples
			if use.examples != _|_ {
				examples: error("explicit examples are unqualified for documented metric enum")
			}
		}
		if !enum {type: use.type}
		if enum && omit {
			type: "string"
			if use.examples == _|_ {
				type: error("OTel metric enum suppression requires resolved examples")
			}
			let nonString = [for member in use.type.members if (member.value & string) == _|_ {member.id}]
			if len(nonString) > 0 {type: error("OTel metric enum suppression requires string values")}
		}
		if enum && !omit && !renderTable {
			type: error("OTel metric enum tables are not supported; qualified enum suppression requires explicit options")
		}
	}
}

#OtelMetricPageRow: {
	metric:      #ResolvedMetric
	renderEnums: *_otelMixedMode | bool
	let current = metric
	let heading = #OtelSignalHeading & {id: current.name}
	anchor: heading.anchor
	let cell = (#OtelTableCell & {input: current.brief}).text
	let badge = _otelSpanBadges[current.stability]
	summary: "| [`\(current.name)`](#\(anchor)) | \(badge) | \(cell) |\n"
	if current.provenance != _|_ {
		body: error("imported metrics are outside this OTel Markdown scope")
	}
	let metricNotes = [for key, value in current if key == "note" if value != "" {
		#OtelNotePart & {label: "Note", input: value}
	}]
	let noteID = "metric.\(current.name)-note-1"
	let noteMarker = strings.Join([for _ in metricNotes {" [[1]](#\(noteID))"}], "")
	let renderedNote = strings.Join([for item in metricNotes {"\n<a id=\"\(noteID)\"></a>**[1]:**\(item.separator)\(item.text)\n"}], "")
	let associations = #OtelAssociations & {
		input: [for key, items in current if key == "entity_associations" for item in items {item}]
	}
	let associationIndex = len(metricNotes) + 1
	let associationID = "metric.\(current.name)-note-\(associationIndex)"
	let associationCell = {
		if !associations.numbered {associations.inline}
		if associations.numbered {"[[\(associationIndex)]](#\(associationID))"}
	}
	let associationNotes = [if associations.numbered {
		"\n<a id=\"\(associationID)\"></a>**[\(associationIndex)]:** \(associations.paragraph)\n"
	}]
	let instrument = {counter: "Counter", updowncounter: "UpDownCounter", gauge: "Gauge", histogram: "Histogram"}[current.instrument]
	let omitKeys = [for name, attrs in otelMetricMarkdown.omitEnumTable if name == current.name for attr, _ in attrs {attr}]
	let enums = {
		for key, use in current.attributes
		if renderEnums && !list.Contains(omitKeys, key) && (use.type & #EnumType) != _|_ {
			let attrKey = key
			(key): (#OtelDocumentedEnum & {key: attrKey, members: use.type.members})
		}
	}
	let enumKeys = list.SortStrings([for key, _ in enums {key}])
	if len(enumKeys) > 1 {section: error("multiple OTel metric enum tables are unqualified")}
	let attributes = {
		for key, use in current.attributes {
			(key): (#OtelMetricAttribute & {
				input:       use
				omit:        list.Contains(omitKeys, key)
				renderTable: enums[key] != _|_
				enumExamples: [for k, value in enums if k == key for example in value.examples {example}]
			}).attribute
		}
	}
	let unit = current.unit & =~"^[^\\x60|\\n\\r]+$"
	let attrTable = (#OtelSignalAttributeTable & {input: attributes, tableScope: "metric.\(current.name)", priorNotes: len(metricNotes) + len(associationNotes)
		enumAnchors: {for k, v in enums {(k): v.id}}
	}).text + strings.Join([for key in enumKeys {"\n" + enums[key].text}], "")
	body: "## \(heading.text)\n\n" + section
	section:
		"| Name | Instrument Type | Unit (UCUM) | Description | Stability | Entity Associations |\n" +
		"| -------- | --------------- | ----------- | -------------- | --------- | ------ |\n" +
		"| `\(current.name)` | \(instrument) | `\(unit)` | \(cell)\(noteMarker) | \(badge) | \(associationCell) |\n\n" +
		"**Requirement Level:** \(_otelSpanRequirements[current.requirement_level].label)\n" + renderedNote + strings.Join(associationNotes, "") +
		strings.Join([if attrTable != "" {"\n" + attrTable}, if attrTable == "" {"\n\n"}], "")
}

_otelMetricNamespaces: {
	for _, metric in _otelDocumentedMetrics {(strings.Split(metric.name, ".")[0]): true}
}

#OtelMetricPage: {
	namespace: #OtelNamespace
	let ns = namespace
	let ids = list.SortStrings([for id, metric in _otelDocumentedMetrics if strings.Split(metric.name, ".")[0] == ns.id {id}])
	let rows = [for id in ids {#OtelMetricPageRow & {metric: _otelDocumentedMetrics[id]}}]
	if !otelMetricMarkdown.allowDuplicateAnchors if len(ids) > 0 if ([for row in rows {row.anchor}] & list.UniqueItems()) == _|_ {
		text: error("metric headings must have unique anchors in namespace \(ns.id)")
	}
	text: (#OtelPageHeader & {template: "metric_namespace"}).text +
		"# \(ns.title) metrics\n\n| Name | Stability | Description |\n| --- | --- | --- |\n" +
		strings.Join([for row in rows {row.summary}], "") + "\n" +
		strings.Join([for row in rows {row.body}], "\n---\n\n")
}

// Per-signal pages. Like the event/entity targets this does not emit other
// signal families or registry/namespace indexes.
_otelMetricOptionErrors: [
	for name, attrs in otelMetricMarkdown.omitEnumTable for key, _ in attrs
	let binding = _otelDocumentedMetrics[name].attributes[key]
	if binding == _|_ || (binding.type & #EnumType) == _|_ {"\(name).\(key)"},
]
otelMetricPages: {
	if len(registry.metric_refinements) > 0 {
		authoring_error: error("metric refinement pages are outside this OTel Markdown scope")
	}
	if len(_otelMetricOptionErrors) > 0 {
		authoring_error: error("OTel metric omitEnumTable requires documented enum bindings: \(_otelMetricOptionErrors)")
	}
	for ns, _ in _otelMetricNamespaces {(ns): (#OtelMetricPage & {namespace: {id: ns}}).text}
}
