@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import "struct"

// Explicit local authoring policies, never Weaver defaults or a Rego adapter.
#BeforeResolutionPolicy: struct.MinFields(1) & {
	[string]: [string & !=""]: true
	[!~"^explicit_(metric|span)_attribute_requirements$"]: _|_
}
