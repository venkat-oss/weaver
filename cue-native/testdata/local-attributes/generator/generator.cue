@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package generator

import "strings"

generatorOutput: {
	if generatorParameters.generate_public_attributes {
		attributes_md: strings.Join([
			for name in generatorInput.attribute_names if strings.HasPrefix(name, "public.") {name},
		], "\n")
	}
}
