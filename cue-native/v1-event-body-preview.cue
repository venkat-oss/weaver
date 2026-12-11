// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

#V1PreviewBodyMetadata: {
	id:                string & !=""
	brief?:            string
	note?:             string
	stability?:        #EventStability
	requirement_level: #Requirement
}

// Only the types exercised by the pristine browser event are represented.
#V1PreviewBodyField: {
	#V1PreviewBodyMetadata
	type: "enum" | "string" | "double"
	if type == "enum" {
		members: [#V1PreviewEnumMember, ...#V1PreviewEnumMember]
		examples?: (#TypedAttributeExamples & {kind: "string"}).value
		if !list.UniqueItems([for member in members {member.id}]) {
			error("duplicate V1 event body enum member ID")
		}
	}
	if type == "string" || type == "double" {
		examples?: (#TypedAttributeExamples & {kind: type}).value
	}
}
#V1PreviewEnumMember: {
	#EnumMember
	value:        string
	annotations?: _|_
	deprecated?:  _|_
}
#V1PreviewBody: {
	#V1PreviewBodyMetadata
	type: "map"
	fields: [#V1PreviewBodyField, ...#V1PreviewBodyField]
	if !list.UniqueItems([for field in fields {field.id}]) {
		error("duplicate V1 event body field ID")
	}
}
#V1PreviewEvent: {
	id:                 string & !=""
	type:               "event"
	name!:              string & !=""
	prefix?:            string
	stability:          #EventStability
	brief:              string
	note?:              string
	requirement_level?: #SignalRequirement
	body:               #V1PreviewBody
}
#V1PreviewDocument: {
	file_format?: "definition/1"
	groups: [#V1PreviewEvent]
}

_v1BodyPreviewPath: string & !="" @tag(source_path)
_v1BodyPreviewDocuments: [{...}]
_v1BodyPreviewTyped: _v1BodyPreviewDocuments & [#V1PreviewDocument]

v1EventBodyPreview: {
	receipt_version: "weaver.cue/v1-event-body-preview/1"
	let authored = _v1BodyPreviewDocuments[0]
	let typedEvent = _v1BodyPreviewTyped[0].groups[0]
	let fields = [for field, _ in authored.groups[0] {field}]
	if list.Contains(fields, "body") && !list.Contains(fields, "name") {
		error("V1 event with a body requires an explicit event name; prefix is not a substitute")
	}
	source: {
		format: "definition/1"
		path:   _v1BodyPreviewPath
		event:  typedEvent
	}
	projection_loss: {
		code:          "legacy_event_body_unrepresentable_v2"
		event_name:    typedEvent.name
		pointer:       "/groups/0/body"
		target_format: "resolved/2.0"
		omitted_paths: ["registry.events[].body", "refinements.events[].body"]
		disposition: "publication_refused"
		message:     "V2 cannot represent the body of \(typedEvent.name). No package was written."
	}
}
