@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0
package registry

import (
	"encoding/json"
	"list"
)

// Explicit local V2 equivalent of the upstream attribute_name_collisions
// policy file: no signal, enum, baseline, or project-level policy decisions.
packagePolicy: {
	attribute_namespace_collisions: true
	attribute_constant_collisions:  true
	rules: close({})
	forbidden_required_metric_attributes: close({})
	exclude: []
}

_policyBaselineFacts?: _|_

resolvedRegistry: dependencies: {
	direct: []
	closure: []
}
dependencySelectorInput: {
	metrics: patterns: []
	events: patterns: []
}

let Enabled = [for name, value in packagePolicy
	if json.Marshal(value) == "true" {name}]
attributeNameCollisionsProfileAdmission: true & (
						len(Enabled) == 2 &&
	list.Contains(Enabled, "attribute_namespace_collisions") &&
	list.Contains(Enabled, "attribute_constant_collisions"))
