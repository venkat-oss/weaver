@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

registry: {
	attributes: {
		"public.beta": {
			type:      "string"
			brief:     "Public beta attribute."
			stability: "stable"
			examples: ["beta"]
		}
		"private.internal": {
			type:      "string"
			brief:     "Internal attribute excluded from generated output."
			stability: "stable"
			examples: ["internal"]
		}
		"public.alpha": {
			type:      "string"
			brief:     "Public alpha attribute."
			stability: "stable"
			examples: ["alpha"]
		}
	}
}
