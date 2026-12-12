@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"list"
	"strings"
)

// This is a consumer projection. Neither flag hides the definition in the
// owning model or package, and dependency export visibility is separate.
groupedAttributeOptions: close({
	ignore_code_generation_annotations: *false | bool
})

_groupedAttributeKeys: list.SortStrings([
	for key, definition in resolvedRegistry.attributes.local
	let excluded = len([for name, annotations in definition if name == "annotations"
		for ns, settings in annotations if ns == "code_generation"
		for field, flag in settings if field == "exclude" && flag {true}]) > 0
	if groupedAttributeOptions.ignore_code_generation_annotations || !excluded {key},
])
_groupedAttributeNamespaces: list.SortStrings(list.UniqueItems() & [
	for name, _ in {for key in _groupedAttributeKeys {(strings.Split(key, ".")[0]): true}} {name},
])

groupedAttributes: [
	for namespace in _groupedAttributeNamespaces {
		root_namespace: namespace
		attributes: [
			for id in _groupedAttributeKeys if strings.Split(id, ".")[0] == namespace {
				resolvedRegistry.attributes.local[id]
				key:            id
				root_namespace: namespace
			},
		]
	},
]
