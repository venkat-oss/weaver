// SPDX-License-Identifier: Apache-2.0

package registry

import "strings"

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
		(strings.Join(parts[:i], ".")): true
	}
}

liveNamespaceShapeAdviceByAttribute: close({
	if _liveCheckLocalScalarSpansOnly == _|_ {
		error("namespace shape advice requires the local scalar replay contract")
	}
	if _liveCheckLocalScalarSpansOnly != _|_ {
		for key, _ in _liveAdviceAttributeKeys {
			(key): {
				let parts = strings.Split(key, ".")

				// The same key can be bound on one span and unbound on another.
				// Advisor supplies the actual lookup result, never a guessed
				// value from the global registry or from the rule caller.
				missingNamespace: [
					if len(parts) == 1 {
						#MissingNamespaceFinding & {context: attribute_key: key}
					},
				]
				boundExtensions: []
				let matches = [
					for i, _ in parts if i > 0
					let prefix = strings.Join(parts[:i], ".")
					if namespacePolicyPrefixes[prefix] != _|_ {prefix},
				]
				unboundExtensions: [
					if len(matches) > 0 {
						#ExtendsNamespaceFinding & {context: {
							attribute_key: key
							namespace:     matches[len(matches)-1]
						}}
					},
				]
			}
		}
	}
})
