@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

#V1PreviewBodyField: #V1AuthoredEventBodyLeaf & {type: "enum" | "string" | "double"}

#V1PreviewBody: {
	#V1AuthoredEventBodyMetadata...
	type: "map"
	fields: [#V1PreviewBodyField, ...#V1PreviewBodyField]
	if !list.UniqueItems([for field in fields {field.id}]) {
		error("duplicate V1 event body field ID")
	}
}
#V1PreviewEventHeader: {
	id:                 string & !=""
	name!:              string & !=""
	prefix?:            string
	stability:          #EventStability
	brief:              string
	note?:              string
	requirement_level?: #SignalRequirement
}
#V1PreviewEvent: {
	#V1PreviewEventHeader...
	type: "event"
	body: #V1PreviewBody
}
#V1PreviewGenAIBodyEvent: {
	id: string
	#V1PreviewEventHeader...
	type!:       "event"
	prefix?:     _|_
	name!:      string
	extends!:    "gen_ai.common.event.attributes"
	deprecated!: {reason!: "uncategorized", note: string & !=""}
	body: (#V1AuthoredEventBodyTree & {depth: 1}).value & {type: "map"}
}
#V1PreviewGenAIHelper: {
	type!:      "attribute_group"
	id!:        "gen_ai.deprecated.event.attributes"
	stability!: "development"
	brief:      string & !=""
	attributes!: [{ref!: "gen_ai.system"}]
}
#V1PreviewGenAIDocument: {
	file_format?: "definition/1"
	groups!: [
		#V1PreviewGenAIHelper,
		#V1PreviewGenAIBodyEvent & {name!: "gen_ai.system.message"},
		#V1PreviewGenAIBodyEvent & {name!: "gen_ai.user.message"},
		#V1PreviewGenAIBodyEvent & {name!: "gen_ai.assistant.message"},
		#V1PreviewGenAIBodyEvent & {name!: "gen_ai.tool.message"},
		#V1PreviewGenAIBodyEvent & {name!: "gen_ai.choice"},
	]
}
#V1PreviewDocument: {
	file_format?: "definition/1"
	groups: [#V1PreviewEvent]
}

_v1BodyPreviewPath: string & !="" @tag(source_path)
_v1BodyPreviewDocuments: [{...}]
#V1PreviewBodyLoss: {
	event_name:    string
	pointer:       string
	code:          "legacy_event_body_unrepresentable_v2"
	target_format: "resolved/2.0"
	omitted_paths: ["registry.events[].body", "refinements.events[].body"]
	disposition:      "publication_refused"
	reverse_mapping?: "unavailable"
	message:          "V2 cannot represent the body of \(event_name). No package was written."
}

v1EventBodyPreview: {
	let authored = _v1BodyPreviewDocuments[0]
	if len(authored.groups) == 1 {
		let typed = authored & #V1PreviewDocument
		let typedEvent = typed.groups[0]
		let fields = [for field, _ in authored.groups[0] {field}]
		if list.Contains(fields, "body") && !list.Contains(fields, "name") {
			error("V1 event with a body requires an explicit event name; prefix is not a substitute")
		}
		receipt_version: "weaver.cue/v1-event-body-preview/1"
		source: {
			format: "definition/1"
			path:   _v1BodyPreviewPath
			event:  typedEvent
		}
		projection_loss: #V1PreviewBodyLoss & {event_name: typedEvent.name, pointer: "/groups/0/body"}
	}
	if len(authored.groups) != 1 {
		// Check the source witness, not the recursive schema disjunction:
		// inspecting a partial body during type evaluation can select its leaf arm.
		for event in authored.groups if event.type == "event" {
			if event.id != "event.\(event.name)" || event.body.id != event.name || event.body.type != "map" {
				error("V1 GenAI event identities must match the authored event name and root map")
			}
		}
		let typed = authored & #V1PreviewGenAIDocument

		receipt_version: "weaver.cue/v1-event-body-preview/2"
		source: {
			format:   "definition/1"
			path:     _v1BodyPreviewPath
			document: typed
		}
		projection_losses: [
			for i, event in typed.groups if event.type == "event" {
				#V1PreviewBodyLoss & {
					event_name:      event.name
					pointer:         "/groups/\(i)/body"
					reverse_mapping: "unavailable"
				}
			},
		]
	}
}
