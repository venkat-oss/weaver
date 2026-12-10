// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"list"
	"strings"
)

// Semantic body only: the namespace page and the in-place snippet add their
// own framing. The compatibility lane deliberately refuses features that it
// cannot render; compact CUE Markdown and the other targets are unaffected.
markdownLinks: upstream: {}

otelSpanMarkdown: {
	requirementURL:     *"https://opentelemetry.io/docs/specs/semconv/general/attribute-requirement-level/" | #OtelDocURL
	recordingErrorsURL: *"https://opentelemetry.io/docs/specs/semconv/general/recording-errors/" | #OtelDocURL
	spanGuidelinesURL:  *"https://opentelemetry.io/docs/specs/otel/trace/api/#span" | #OtelDocURL
}

#OtelDocURL:      string & =~"^https?://[a-zA-Z0-9.:-]+[/#?a-zA-Z0-9._~%+=&-]*$"
#OtelSpanDocKey:  #MarkdownAttributeKey & !~"_"
#OtelSpanExample: string & !~"[\u0060|\r\n]"

_otelSpanBadges: {
	stable:      "![Stable](https://img.shields.io/badge/-stable-lightgreen)"
	development: "![Development](https://img.shields.io/badge/-development-blue)"
}
_otelSpanRequirements: {
	required: {position: 1, label: "`Required`"}
	recommended: {position: 3, label: "`Recommended`"}
	opt_in: {position: 4, label: "`Opt-In`"}
}

#OtelTableCell: {
	input: string
	let description = strings.Join([
		for line in strings.Split(input, "\n") let tidy = strings.TrimSpace(line) if tidy != "" {tidy},
	], "<br>")
	text: strings.Replace(strings.Replace(strings.Replace(description, "\\|", "\u0000", -1), "|", "\\|", -1), "\u0000", "\\|", -1)
}

#OtelNotePart: {
	label:    "Note" | "Requirement level"
	input:    string
	text:     strings.TrimSpace(input)
	numbered: len(strings.Split(text, "")) > 50 || strings.Contains(text, "\n") ||
		strings.Contains(text, "|") || strings.HasPrefix(text, ">") || strings.HasPrefix(text, "```")
	block: strings.HasPrefix(text, ">") || strings.HasPrefix(text, "```") || strings.HasPrefix(text, "|")
	separator: {if block {"\n\n"}, if !block {" "}}
}

#OtelNumberedAttributes: {
	ordered: [...string]
	attributes: [string]: _
	scope: string
	let sourceRows = [
		for key in ordered {
			let object = attributes[key]
			input: object
			numbered: (#OtelSpanAttribute & {attribute: object}).needsFootnote
		},
	]
	rows: [
		for i, source in sourceRows {
			let earlier = [for j, prior in sourceRows if j < i if prior.numbered {j}]
			#OtelSpanAttribute & {
				attribute:     source.input
				footnoteScope: scope
				if source.numbered {footnoteNumber: len(earlier) + 1}
				if !source.numbered {footnoteNumber: 0}
			}
		},
	]
	notes: strings.Join([
		if len([for row in rows if row.needsFootnote {row}]) > 0 {
			"\n" + strings.Join([for row in rows if row.needsFootnote {row.footnote}], "\n")
		},
	], "")
}

#OtelSpanAttribute: {
	attribute: {
		key:               #OtelSpanDocKey
		type:              #ConcreteAttributeType
		brief:             string & !=""
		stability:         "stable" | "development"
		requirement_level: #Requirement
		examples?:         #Examples
		provenance?: {source: #SchemaURL}
		deprecated?:        #V2Deprecation
		note?:              string
		sampling_relevant?: bool
	}
	let a = attribute
	for field, item in a {
		if field == "deprecated" || (field == "sampling_relevant" && item == true) {
			row:          error("unsupported OTel Markdown attribute field \(field) for \(a.key)")
			namespaceRow: error("unsupported OTel Markdown attribute field \(field) for \(a.key)")
		}
	}
	if !(a.type == "string" || a.type == "int") {
		row:          error("unsupported OTel Markdown attribute type for \(a.key): expected string or int")
		namespaceRow: error("unsupported OTel Markdown attribute type for \(a.key): expected string or int")
	}
	let anchor = (#AttributeAnchor & {key: a.key})
	let display = "`\(a.key)`"
	let origins = [for field, item in a if field == "provenance" {item}]
	link: string
	if len(origins) == 0 {
		link: "[\(display)](\(markdownLinks.registryRoot)/\(anchor.namespace)/README.md#\(anchor.id))"
	}
	if len(origins) == 1 {
		let upstream = (#AttributeDocLink & {attribute: {key: a.key, provenance: origins[0]}})._href
		if upstream == "" {link: display}
		if upstream != "" {link: "[\(display)](\(upstream))"}
	}
	let cell = (#OtelTableCell & {input: a.brief}).text
	let ordinal = {
		if (a.requirement_level & string) != _|_ {_otelSpanRequirements[a.requirement_level]}
		if (a.requirement_level & string) == _|_ {{position: 2, label: "`Conditionally Required`"}}
	}
	let notes = [
		for field, item in a if field == "requirement_level" if (item & string) == _|_ {
			#OtelNotePart & {label: "Requirement level", input: item.conditionally_required}
		},
		for field, item in a if field == "note" {
			#OtelNotePart & {label: "Note", input: item}
		},
	]
	let numbered = [for part in notes if part.numbered {part}]
	needsFootnote:  len(numbered) > 0
	footnoteScope:  string
	footnoteNumber: int & >=0
	let anchorID = {
		if footnoteScope == "" {"note-\(footnoteNumber)"}
		if footnoteScope != "" {"\(footnoteScope)-note-\(footnoteNumber)"}
	}
	let marker = " [[\(footnoteNumber)]](#\(anchorID))"
	let tails = {
		for part in notes if part.text != "" {
			(part.label): {
				if part.numbered {marker}
				if !part.numbered {" \(part.text)"}
			}
		}
	}
	let requirementTail = strings.Join([for label, tail in tails if label == "Requirement level" {tail}], "")
	let noteTail = strings.Join([for label, tail in tails if label == "Note" {tail}], "")
	if needsFootnote {
		footnoteNumber: >0
		footnote: "<a id=\"\(anchorID)\"></a>**[\(footnoteNumber)] \(display):**" + strings.Join([
			if len(numbered) == 1 {"\(numbered[0].separator)\(numbered[0].text)"},
			if len(numbered) > 1 {
				strings.Join([for part in numbered {"\n\n**\(part.label):**\(part.separator)\(part.text)"}], "")
			},
		], "") + "\n"
	}
	if !needsFootnote {footnote: ""}
	let badge = _otelSpanBadges[a.stability]
	let exampleText = strings.Join([
		for field, values in a if field == "examples" {
			let examples = {
				if (values & #ExampleAtom) != _|_ {[values]}
				if (values & [...#ExampleAtom]) != _|_ {values}
			}
			strings.Join([
				for item in examples {
					let printed = {
						if a.type == "string" {strings.TrimSpace(item & #OtelSpanExample)}
						if a.type == "int" {"\(item & #Int64)"}
					}
					"`\(printed)`"
				},
			], "; ") + " "
		},
	], "")
	position:     ordinal.position
	row:          "| \(link) | \(badge) | \(ordinal.label)\(requirementTail) | \(a.type) | \(cell)\(noteTail) | \(exampleText)|\n"
	namespaceRow: "| <a id=\"\(anchor.id)\">\(display)</a> | \(badge) | \(a.type) | \(cell)\(noteTail) | \(exampleText)|\n"
}

#OtelSpanBody: {
	span: #ResolvedSpan & {type: #OtelSpanDocKey}
	let s = span
	for field, _ in s if field == "deprecated" || field == "links" {
		text: error("unsupported OTel span Markdown field \(field) for \(s.type)")
	}
	for field, value in s if field == "entity_associations" if len(value) > 0 {
		text: error("unsupported OTel span entity associations for \(s.type)")
	}
	for field, _ in s.name if field == "templates" {
		text: error("unsupported OTel span name templates for \(s.type)")
	}
	let attrs = {
		for attributeKey, value in s.attributes {
			(attributeKey): (#OtelSpanAttribute & {attribute: {key: attributeKey, value}})
		}
	}
	let chosenOrder = list.Sort([for key, _ in attrs {key}], {
		x: string
		y: string
		let a = attrs[x].position
		let b = attrs[y].position
		less: a < b || (a == b && x < y)
	})
	let original = {for key, item in attrs {(key): item.attribute}}
	let layout = #OtelNumberedAttributes & {ordered: chosenOrder, attributes: original, scope: "span.\(s.type)"}
	let table = strings.Join([
		if len(chosenOrder) > 0 {
			"**Attributes:**\n\n" +
			"| Key | Stability | [Requirement Level](\(otelSpanMarkdown.requirementURL)) | Value Type | Description | Example Values |\n" +
			"| --- | --- | --- | --- | --- | --- |\n" +
			strings.Join([for row in layout.rows {row.row}], "") + layout.notes
		},
	], "")
	let note = strings.Join([for key, value in s if key == "note" && value != "" {"\n\n\(strings.TrimSpace(value))"}], "")
	let nameNote = strings.Join([for key, value in s.name if key == "note" && value != "" {"\n\(strings.TrimSpace(value))"}], "")
	let header =
	"**Status:** \(_otelSpanBadges[s.stability])\n\n" +
	strings.TrimSpace(s.brief) + note + "\n\n" +
	"**Span name:** MUST follow the overall [guidelines for span names](\(otelSpanMarkdown.spanGuidelinesURL))." + nameNote + "\n\n" +
	"**Requirement Level:** \(_otelSpanRequirements[s.requirement_level].label)\n\n" +
	"**Span kind:** SHOULD be `\(strings.ToUpper(s.kind))`.\n\n" +
	"**Span status:** SHOULD follow the [Recording Errors](\(otelSpanMarkdown.recordingErrorsURL)) document."
	text: {
		if table == "" {header + "\n"}
		if table != "" {header + "\n\n" + table}
	}
}

otelSpanBodies: {
	for id, resolved in resolvedRegistry.spans {
		(id): (#OtelSpanBody & {span: resolved}).text
	}
}
