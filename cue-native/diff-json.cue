@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"list"
)

diffBaseline: #DiffSide

#DiffCategory: {
	current: #DiffSubjects
	prior:   #DiffSubjects
	let currentKeys = list.SortStrings([for name, _ in current {
		name...
	}])
	let priorKeys = list.SortStrings([for name, _ in prior {
		name...
	}])
	changes: [
		for identifier in currentKeys if !list.Contains(priorKeys, identifier) {
			type: "added"
			name: identifier
		},
		for identifier in currentKeys
		if list.Contains(priorKeys, identifier)
		for field, latest in current[identifier] if field == "deprecated"
		let from = [for k, previous in prior[identifier] if k == "deprecated" {
			close(previous)...
		}]
		if from != [latest] {
			if latest.reason == "renamed" {
				type:     "renamed"
				old_name: identifier
				new_name: latest.renamed_to
				note:     latest.note...
			}
			if latest.reason != "renamed" {
				type: latest.reason...
				name: identifier
				note: latest.note...
			}
		},
		for identifier in priorKeys if !list.Contains(currentKeys, identifier) {
			type: "removed"
			name: identifier
		},
	]
}

diffJSON: {
	changes: {
		for category, subjects in diffInput.categories {
			(category): (#DiffCategory & {
				current: subjects...
				prior:   diffBaseline.categories[category]...
			}).changes...
		}
	}
	head: semconv_version:     diffInput.version
	baseline: semconv_version: diffBaseline.version
}
