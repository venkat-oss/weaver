// SPDX-License-Identifier: Apache-2.0

package registry

// An explicit local policy, never a default Weaver policy or a Rego adapter.
// Each listed metric must spell out the requirement level on every direct
// attribute reference. A ref_group is deliberately not a direct reference.
#BeforeResolutionPolicy: close({
	explicit_metric_attribute_requirements!: [string & !=""]: true
})
