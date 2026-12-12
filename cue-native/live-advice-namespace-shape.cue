@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

liveNamespaceShapeAdviceByAttribute: close({
	if _liveCheckLocalScalarSpansOnly == _|_ {
		error("namespace shape advice requires the local scalar replay contract")
	}
	if _liveCheckLocalScalarSpansOnly != _|_ {
		for key, _ in _liveAdviceAttributeKeys {
			(key): {
				let rule = #LiveNamespaceShapeByKey & {attributeKey: key}
				missingNamespace:  rule.missingNamespace
				boundExtensions:   rule.boundExtensions
				unboundExtensions: rule.unboundExtensions
			}
		}
	}
})
