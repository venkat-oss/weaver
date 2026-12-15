@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0
package registry

import (
	"encoding/json"
	"list"
)

// This fixed profile replaces just the pinned brief/namespace pair of
// Rego rules. An explicit profile must not become an implicit Rego selector.
packagePolicy: {
	metric_brief_period:         true
	metric_namespace_collisions: true
	rules: {}
	forbidden_required_metric_attributes: {}
	exclude: []
}

let Enabled = [for name, value in packagePolicy
	if json.Marshal(value) == "true" {name}]

// Default-false rules from the canonical policy table remain visible.
// Reject any additional enabled rule, even when supplied by the CUE model.
metricNamingProfileAdmission: true & (
				len(Enabled) == 2 &&
	list.Contains(Enabled, "metric_brief_period") &&
	list.Contains(Enabled, "metric_namespace_collisions") &&
	len(packagePolicy.rules) == 0 &&
	len(packagePolicy.forbidden_required_metric_attributes) == 0 &&
	len(packagePolicy.exclude) == 0)
