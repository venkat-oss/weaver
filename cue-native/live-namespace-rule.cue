@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"list"
	"strings"
)

#MissingNamespaceFinding: {
	id:    "missing_namespace"
	level: "improvement"
	context: attribute_key: string
	message: "Attribute key '\(context.attribute_key)' must include a namespace (e.g. '{namespace}.{attribute_key}')"
}

#ExtendsNamespaceFinding: {
	id:    "extends_namespace"
	level: "information"
	context: {
		attribute_key: string
		namespace:     string
	}
	message: "Attribute key '\(context.attribute_key)' collides with existing namespace '\(context.namespace)'"
}

// Stock indexes proper prefixes of known ordinary keys, including deprecated
// ones. A declaration being present isn't evidence of a sample lookup hit.
let namespacePolicyPrefixes = {
	for key, _ in resolvedRegistry.attributes.visible
	let parts = strings.Split(key, ".")
	for i, _ in parts if i > 0 {
		(strings.Join(list.Take(parts, i), ".")): true
	}
}

#LiveNamespaceShapeByKey: {
	attributeKey: string
	let parts = strings.Split(attributeKey, ".")
	missingNamespace: [
		if len(parts) == 1 {
			#MissingNamespaceFinding & {context: attribute_key: attributeKey}
		},
	]
	boundExtensions: []
	let matches = [
		for i, _ in parts if i > 0
		let prefix = strings.Join(list.Take(parts, i), ".")
		if namespacePolicyPrefixes[prefix] != _|_ {prefix},
	]
	unboundExtensions: [
		if len(matches) > 0 {
			#ExtendsNamespaceFinding & {
				context: {
					attribute_key: attributeKey
					namespace:     matches[len(matches)-1]
				}
			}
		},
	]
}
