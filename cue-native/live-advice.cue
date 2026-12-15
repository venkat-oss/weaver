@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import "strings"

// Only the attribute keys are needed by this rule. A replay batches and
// deduplicates them; the host attaches each finding to each sample occurrence.
_liveAdviceAttributeKeys: {[string]: true}

#IllegalNamespaceFinding: {
	id:    "illegal_namespace"
	level: "violation"
	context: {
		attribute_key: string
		namespace:     string
	}
	message: "Namespace '\(context.namespace)' collides with existing attribute '\(context.attribute_key)'"
}

// Attribute facts come from the canonical snapshot, never from sample input.
// Keep this experiment on the current local-registry replay boundary.
_liveAdviceRegistrySupported: true & (len(resolvedRegistry.dependencies.closure) == 0)
_liveAdviceActiveAttributes: {
	for key, attr in resolvedRegistry.attributes.visible
	if (attr.type & #TemplateAttributeType) == _|_ && attr.deprecated == _|_ {(key): true}
}

liveAdviceByAttribute: close({
	if _liveAdviceRegistrySupported {
		for key, _ in _liveAdviceAttributeKeys
		let parts = strings.Split(key, ".") {
			(key): [
				for i, _ in parts if i > 0
				let prefix = strings.Join(parts[:i], ".")
				if _liveAdviceActiveAttributes[prefix] != _|_ {
					#IllegalNamespaceFinding & {context: {attribute_key: key, namespace: prefix}}
				},
			]
		}
	}
})
