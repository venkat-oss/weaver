// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"list"
	"struct"
)

// A deliberately bounded CUE policy contract. There is no Rego interpreter or
// implicit translation of Weaver's policy filters on this path.
packagePolicy: close({
	forbidden_required_metric_attributes: struct.MinFields(1) & {[string]: true}
	exclude: *[] | [...close({
		id:          "forbidden_required_metric_attribute"
		signal_type: "metric"
		signal_name: string & !=""
	})]
})

_rawPackageFindings: [
	for m in materialized.metrics
	for a in m.attributes
	if a.requirement_level == "required"
	if packagePolicy.forbidden_required_metric_attributes[a.key] != _|_ {
		{
			id:          "forbidden_required_metric_attribute"
			signal_type: "metric"
			signal_name: m.name
			level:       "violation"
			message:     "This attribute must not be required."
			context: attr: a.key
		}
	},
]
packageFindings: [
	for f in _rawPackageFindings
	if !list.Contains(packagePolicy.exclude, {id: f.id, signal_type: f.signal_type, signal_name: f.signal_name}) {
		f
	},
]
