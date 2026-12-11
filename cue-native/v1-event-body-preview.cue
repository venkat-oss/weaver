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

// Bounded source grammar. "undefined" is a V1 spelling, not a coercion
// to any or a V2 output. Its only admitted examples are authored strings.
#V1PreviewBodyLeaf: {
	#V1PreviewBodyMetadata
	type!: "enum" | "string" | "double" | "int" | "undefined"
	if type == "enum" {
		members: [#V1PreviewEnumMember, ...#V1PreviewEnumMember]
		examples?: (#TypedAttributeExamples & {kind: "string"}).value
		if !list.UniqueItems([for member in members {member.id}]) {
			error("duplicate V1 event body enum member ID")
		}
	}
	if type == "string" || type == "double" || type == "int" {
		examples?: (#TypedAttributeExamples & {kind: type}).value
	}
	if type == "undefined" {examples?: [string, ...string]}
}
#V1PreviewBodyField: #V1PreviewBodyLeaf & {type: "enum" | "string" | "double"}

// Parameterized by depth, not event name; both shapes share the checked
// metadata and leaf domain. No deeper containers have a source contract.
#V1PreviewBodyTree: {
	depth: int & >=1 & <=4
	value: #V1PreviewBodyLeaf | {
		#V1PreviewBodyMetadata
		type!: "map" | "map[]"
		if depth >= 4 {error("V1 event body exceeds four levels")}
		if depth < 4 {
			let NextDepth = depth + 1
			let child = (#V1PreviewBodyTree & {depth: NextDepth}).value
			fields: [child, ...child]
			if !list.UniqueItems([for field in fields {field.id}]) {
				error("duplicate V1 event body field ID")
			}
		}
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
	#V1PreviewEventHeader
	type: "event"
	body: #V1PreviewBody
}
#V1PreviewGenAIBodyEvent: {
	id: string
	#V1PreviewEventHeader
	type!:       "event"
	prefix?:     _|_
	Label=name!: string
	extends!:    "gen_ai.common.event.attributes"
	deprecated!: {reason!: "uncategorized", note: string & !=""}
	body: (#V1PreviewBodyTree & {depth: 1}).value
	if id != "event.\(Label)" || body.id != Label || body.type != "map" {
		error("V1 GenAI event identities must match the authored event name and root map")
	}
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
