@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package generator

generatorOutput: {
	always_md: "always"
	if generatorParameters.gen_readme {
		readme_md: "readme"
	}
}
