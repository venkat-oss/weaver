@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"list"
	"strings"
)

#DiffANSIStyle: {
	prefix: [...int]
	value:  string
	text: strings.Join([for code in prefix {"\u001b[\(code)m"}], "") + value +
		strings.Repeat("\u001b[0m", len(prefix))
}

#DiffANSIName: #DiffANSIStyle & {prefix: [97]}

// Stock omits attribute-group rows from both terminal formats, not from diffJSON.
_diffANSICategories: [
	{key: "registry_attributes", title: "Registry Attributes"},
	{key: "metrics", title: "Metrics"},
	{key: "events", title: "Events"},
	{key: "spans", title: "Spans"},
	{key: "resources", title: "Resources"},
]

_diffANSISections: [
	{key: "added", title: "Added", label: "Added         "},
	{key: "renamed", title: "Renamed", label: "Renamed       "},
	{key: "obsoleted", title: "Obsoleted", label: "Obsoleted     "},
	{key: "uncategorized", title: "Uncategorized", label: "Uncategorized "},
	{key: "removed", title: "Removed", label: "Removed       "},
]

#DiffANSIKind: "added" | "renamed" | "obsoleted" | "uncategorized" | "removed"

#DiffANSISectionRows: {
	label:    string
	kind:     #DiffANSIKind
	category: string
	title:    string
	changes:  [...{type: #DiffANSIKind, ...}]
	let matching = [for row in changes if row.type == kind {
		close(row)...
	}]
	let keys = [for row in matching {
		if kind == "renamed" {
			row.old_name...
		}
		if kind != "renamed" {
			row.name...
		}
	}]

	// Stock sorts on a missing name for renames, leaving hash iteration order.
	// Use old_name explicitly and break case-fold collisions deterministically.
	let order = list.Sort([for index, _ in matching {
		index...
	}], {
		x: int
		y: int
		let a = strings.ToLower(keys[x])
		let b = strings.ToLower(keys[y])
		less: a < b || (a == b && (keys[x] < keys[y] || (keys[x] == keys[y] && x < y)))
	})
	count: len(matching)
	if len(matching) == 0 {text: ""}
	if len(matching) > 0 {
		let heading = title + " " + category + ":"
		text: (#DiffANSIStyle & {prefix: [32, 1], value: heading}).text + "\n" + strings.Join([
			for index in order let row = matching[index] {
				if kind == "renamed" {
					let previous = (#DiffANSIName & {
						value: row.old_name...
					}).text
					let next = (#DiffANSIName & {
						value: row.new_name...
					}).text
					let note = strings.Join([
						for field, value in row if field == "note" && value != "" {" (Note: \(value))"},
					], "")
					"  - Rename \(previous) to \(next)\(note)\n"
				}
				if kind != "renamed" {
					let name = (#DiffANSIName & {
						value: row.name...
					}).text
					if kind == "added" {"  - Add \(name)\n"}
					if kind == "removed" {"  - \(name)\n"}
					if kind == "obsoleted" || kind == "uncategorized" {
						"  - \(name) (Note: \(row.note))\n"
					}
				}
			},
		], "") + "\n"
	}
}

_diffANSIPages: [
	for category in _diffANSICategories {
		title: category.title
		let rows = diffJSON.changes[category.key]
		sections: [
			for section in _diffANSISections {
				let sectionKind = section.key
				let sectionTitle = section.title
				let name = strings.Join([
					if sectionKind == "added" || sectionKind == "renamed" {
						category.title...
					},
					if sectionKind != "added" && sectionKind != "renamed" {
						category.key...
					},
				], "")

				close(#DiffANSISectionRows & {
					label:    section.label...
					kind:     sectionKind...
					category: name
					title:    sectionTitle...
					changes:  rows...
				})...
			},
		]
		visible: len(rows) > 0
	},
]

diffANSI: {
	let title = "Schema Changes between `\(diffJSON.head.semconv_version)` and `\(diffJSON.baseline.semconv_version)`"
	let header = (#DiffANSIStyle & {prefix: [1, 31], value: title}).text
	"\n" + header + "\n\n" + strings.Join([
		for page in _diffANSIPages if page.visible {
			let heading = "List of Changes to " + page.title
			(#DiffANSIStyle & {prefix: [1, 36], value: heading}).text + "\n" +
				strings.Join([for section in page.sections {
					section.text...
				}], "")
		},
	], "")
}

diffANSIStats: {
	let title = "Summary of Schema Changes between \(diffJSON.head.semconv_version) and \(diffJSON.baseline.semconv_version)"
	let header = (#DiffANSIStyle & {prefix: [1, 31], value: title}).text
	"\n" + header + "\n\n" + strings.Join([
		for page in _diffANSIPages {
			let heading = page.title + " Changes"
			(#DiffANSIStyle & {prefix: [32], value: heading}).text + "\n" +
				strings.Join([for section in page.sections {"    \(section.label): \(section.count)\n"}], "") + "    \n"
		},
	], "")
}
