@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"list"
	"strings"
)

_diffMarkdownCategories: [
	{key: "registry_attributes", title: "Registry Attributes"},
	{key: "metrics", title: "Metrics"},
	{key: "events", title: "Events"},
	{key: "spans", title: "Spans"},
	{key: "resources", title: "Resources"},
]

_diffMarkdownSections: [
	{key: "added", title: "Added"},
	{key: "renamed", title: "Renamed"},
	{key: "obsoleted", title: "Obsoleted"},
	{key: "uncategorized", title: "Uncategorized"},
	{key: "removed", title: "Removed"},
]

// Pinned stock MiniJinja compares ASCII-folded keys and preserves the
// original order of equal keys. Go's strings.ToLower folds non-ASCII too.
#DiffMarkdownStockSortKey: {
	input: string
	output: strings.Join([for rune in strings.Split(input, "") {
		if rune =~ "^[A-Z]$" {strings.ToLower(rune)}
		if rune !~ "^[A-Z]$" {rune}
	}], "")
}

#RenderDiffMarkdown: {
	stock_report: *false | bool
	let body = [
		for category in _diffMarkdownCategories
		let rows = diffJSON.changes[category.key]
		if len(rows) > 0 {
			"## \(category.title)\n" + strings.Join([
				for section in _diffMarkdownSections
				let matching = [for row in rows if row.type == section.key {row}]
				let keys = [for row in matching if section.key != "renamed" {
					if stock_report {(#DiffMarkdownStockSortKey & {input: row.name}).output}
					if !stock_report {strings.ToLower(row.name)}
				}]
				let order = list.Sort([for index, _ in matching {index}], {
					x: int
					y: int
					if section.key == "renamed" {
						less: x < y
					}
					if section.key != "renamed" {
						let a = keys[x]
						let b = keys[y]
						less: a < b || (a == b && x < y)
					}
				})
				if len(matching) > 0 {
					"### \(section.title)\n" + strings.Join([
						for index in order let row = matching[index] {
							if row.type == "renamed" {
								let note = {
									if stock_report {
										// Stock adds a display fallback for absent/null notes.
										// A present empty note is still an authored value.
										let notes = [for field, value in row if field == "note" && value != null {value}]
										if len(notes) == 0 {" (Note: Replaced by `\(row.new_name)`.)"}
										if len(notes) == 1 {" (Note: \(notes[0]))"}
									}
									if !stock_report {
										strings.Join([if row.note != "" {" (Note: \(row.note))"}], "")
									}
								}
								"- \(row.old_name) --> \(row.new_name)\(note)\n"
							}
							if row.type == "obsoleted" || row.type == "uncategorized" {
								"- \(row.name) (Note: \(row.note))\n"
							}
							if row.type == "added" || row.type == "removed" {
								"- \(row.name)\n"
							}
						}
					], "") + "\n"
				}
			], "")
		}
	]

	text: "# Summary of Schema Changes\n## Registry versions\nBaseline: \(diffJSON.baseline.semconv_version)\n\nHead: \(diffJSON.head.semconv_version)\n\n" + strings.Join(body, "")
}

diffMarkdown: (#RenderDiffMarkdown & {stock_report: false}).text
diffMarkdownStock: (#RenderDiffMarkdown & {stock_report: true}).text
