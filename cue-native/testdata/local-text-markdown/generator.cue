@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0
package generator

textGenerator: {
	package_config: {
		acronyms: ["iOS", "API", "URL"]
		text_maps: {
			type_mapping: int: "int64"
			namespace_mapping: {CICD: "WRONG", EXTRA: "kept"}
		}
	}
	project_config: {
		acronyms: ["gRPC", "SDK", "IOS"]
		text_maps: namespace_mapping: CICD: "CI/CD"
	}
	lines: [
		{kind: "acronym", value: "api url ios grpc sdk http"},
		{kind: "map", map: "namespace_mapping", value: "CICD"},
		{kind: "map", map: "namespace_mapping", value: "EXTRA", fallback: "dropped"},
		{kind: "map", map: "type_mapping", value: "int"},
		{kind: "acronym", value: "api-url,\tios  grpc! sdk_http"},
		{kind: "map", map: "not_configured", value: "preserve"},
	]
}
