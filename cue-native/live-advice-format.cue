@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

#InvalidAttributeFormatFinding: {
	id:    "invalid_format"
	level: "violation"
	context: attribute_key: string
	message: "Attribute key '\(context.attribute_key)' does not match name formatting rules."
}

// Stock exempts a sample only if the current live-check lookup resolves a
// template. The current scalar replay contract excludes all templates, so
// this rule needs no second attribute resolver or caller-supplied lookup.
liveAttributeFormatAdviceByAttribute: close({
	if _liveCheckLocalScalarSpansOnly == _|_ {
		error("attribute format advice requires the local scalar replay contract")
	}
	if _liveCheckLocalScalarSpansOnly != _|_ {
		for key, _ in _liveAdviceAttributeKeys {
			(key): [
				if key !~ "^[a-z][a-z0-9]*([._][a-z0-9]+)*$" {
					#InvalidAttributeFormatFinding & {context: attribute_key: key}
				},
			]
		}
	}
})
