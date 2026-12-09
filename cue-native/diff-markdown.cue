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

_diffMarkdownBody: [
	for category in _diffMarkdownCategories
	let rows = diffJSON.changes[category.key]
	if len(rows) > 0 {
		"## \(category.title)\n" + strings.Join([
			for section in _diffMarkdownSections
			let matching = [for row in rows if row.type == section.key {row}]
			let order = list.Sort([for index, _ in matching {index}], {
				x: int
				y: int
				if section.key == "renamed" {
					less: x < y
				}
				if section.key != "renamed" {
					let a = strings.ToLower(matching[x].name)
					let b = strings.ToLower(matching[y].name)
					less: a < b || (a == b && x < y)
				}
			})
			if len(matching) > 0 {
				"### \(section.title)\n" + strings.Join([
					for index in order let row = matching[index] {
						if row.type == "renamed" {
							"- \(row.old_name) --> \(row.new_name)\(strings.Join([if row.note != "" {" (Note: \(row.note))"}], ""))\n"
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

diffMarkdown: "# Summary of Schema Changes\n## Registry versions\nBaseline: \(diffJSON.baseline.semconv_version)\n\nHead: \(diffJSON.head.semconv_version)\n\n" + strings.Join(_diffMarkdownBody, "")
