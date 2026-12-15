@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

actual:   _
expected: _
want:     _

#DiagnosticFindings: {
	diagnostics: _
	findings: [
		for d in diagnostics
		if d.error.type != _|_
		if d.error.type == "policy_violation" {
			let f = d.error.violation
			{id: f.id, signal_type: f.signal_type, signal_name: f.signal_name, attr: f.context.attr, level: f.level}
		},
	]
}
#Check: {
	findings: [...{
		id:          "forbidden_required_metric_attribute"
		signal_type: "metric"
		signal_name: string
		attr:        "demo.request.id"
		level:       "violation"
	}]
	names: list.SortStrings([for f in findings {f.signal_name}])
}
cueResult: (#Check & {findings: (#DiagnosticFindings & {diagnostics: actual}).findings}).names
stockResult: (#Check & {findings: (#DiagnosticFindings & {diagnostics: expected}).findings}).names
parity: true & (cueResult == want) & (stockResult == want)
