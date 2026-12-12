@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

_orgAdviceDefinition: close({
	liveAdvicePolicy!: close({
		forbidden!: [string]: string
	})
})

// Observe only exact keys; the host binds each finding to its original
// occurrence and applies the established report filters and counters.
organizationAdviceByAttribute: close({
	for key, _ in _liveAdviceAttributeKeys {
		(key): [
			if _orgAdviceDefinition.liveAdvicePolicy.forbidden[key] != _|_ {
				id:      "org_restricted_attribute"
				level:   "violation"
				message: _orgAdviceDefinition.liveAdvicePolicy.forbidden[key]
				context: attribute_key: key
			},
		]
	}
})
