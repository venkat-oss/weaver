@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

native:   _
expected: _
fromWeaver: [
	for d in expected if d.error.type != _|_ if d.error.type == "policy_violation" {
		{
			id:       d.error.violation.context.id
			type:     d.error.violation.id
			category: d.error.violation.context.category
			group:    d.error.violation.context.group
			attr:     d.error.violation.context.attr
		}
	},
]
parity: true & (native.findings == fromWeaver) & (native.passed == (len(fromWeaver) == 0))
