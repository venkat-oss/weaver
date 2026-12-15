@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

// Preview admits only a strict-decoded historical telemetry resource shape.
// Do not reuse the stock resolved entity or attribute_group as source.
#TelemetryResourceAttribute: {
	id!:    string & !=""
	type!:  "string"
	brief!: string
	note?:  string
	examples?: [...string]
}
#TelemetryResourceGroup: {
	id!:     "telemetry_experimental"
	prefix!: "telemetry"
	type!:   "resource"
	brief!:  string
	attributes!: [#TelemetryResourceAttribute & {id!: "auto.version"}] |
		[
			#TelemetryResourceAttribute & {id!: "distro.name"},
			#TelemetryResourceAttribute & {id!: "distro.version"},
		]
}
#V1TelemetryResourceDocument: {
	file_format?: "definition/1"
	groups!: [#TelemetryResourceGroup]
}

_v1ResourcePreviewPath: string & !="" @tag(source_path)
_v1ResourcePreviewDocuments: [#V1TelemetryResourceDocument]
v1ResourceCarrierPreview: {
	receipt_version: "weaver.cue/v1-resource-carrier-preview/1"
	source: {
		path:           _v1ResourcePreviewPath
		representation: "typed_authored_source"
		document:       _v1ResourcePreviewDocuments[0]
	}
	wire_assessment: {
		target_format:            "resolved/2.0"
		disposition:              "publication_refused"
		reverse_mapping:          "unavailable"
		rollout_authorized:       false
		resource_carrier_pointer: "/groups/0/type"
		authored_prefix_pointer:  "/groups/0/prefix"
		code:                     "legacy_resource_carrier_not_preserved_in_v2_projection"
	}
}
