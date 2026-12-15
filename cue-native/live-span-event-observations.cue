@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

// Key-only replay observations. JSON parsing and scalar-value admission happen
// at the host boundary; advice in this scope does not need attribute values.
// An event's sample name and position don't identify its parent's signal match.
#ReplayKeyAttribute: close({
	key: string
})

#ReplayKeySpanEvent: close({
	name: string
	attributes: [...#ReplayKeyAttribute]
})

#ReplayKeySpan: close({
	name: string
	attributes: [...#ReplayKeyAttribute]
	events: [...#ReplayKeySpanEvent]
})

#OccurrenceLookupEvidence: close({
	attributeKey: string
	hit:          bool
})

// Future host adapter inputs. Attribute position is scoped to the immutable
// replay batch, not a stable registry identity or an OTLP session identifier.
// A separate host observation must come from the actual Advisor lookup, never
// from the presence of the name in the registry or from its parent span.
_replayKeySpans: [...#ReplayKeySpan]
_replayOccurrenceLookups: {[string]: #OccurrenceLookupEvidence}

let occurrenceOrder = list.Concat([
	for si, span in _replayKeySpans {
		list.Concat([[
			for ai, attribute in span.attributes {
				id:           "span:\(si)/attribute:\(ai)"
				attributeKey: attribute.key
				attribution: {signalType: "span", signalName: span.name}
				sample: {
					kind:           "span"
					spanIndex:      si
					attributeIndex: ai
				}
			},
		], [
			for ei, event in span.events
			for ai, attribute in event.attributes {
				id:           "span:\(si)/event:\(ei)/attribute:\(ai)"
				attributeKey: attribute.key
				attribution: {signalType: "span", signalName: span.name}
				sample: {
					kind:           "span_event"
					spanIndex:      si
					eventIndex:     ei
					eventName:      event.name
					attributeIndex: ai
				}
			},
		]])
	},
])

// Join the exact expected ID/key set to separately measured lookup evidence.
// A known key observed on the wrong event or repeated on different spans may
// have a different hit result. Refuse missing or extra occurrences rather
// than silently assuming a default match or zipping two lists by position.
let expectedIDs = [for occurrence in occurrenceOrder {occurrence.id}]
let providedIDs = [for id, _ in _replayOccurrenceLookups {id}]

liveSpanEventKeyObservations: close({
	// Compare exact sets explicitly; close() around generated fields alone
	// does not reliably exclude unobserved IDs during expression export.
	if list.SortStrings(expectedIDs) != list.SortStrings(providedIDs) {
		error("lookup evidence does not cover the exact observed occurrence IDs")
	}
	occurrences: [
		for occurrence in occurrenceOrder {
			let measured = _replayOccurrenceLookups[occurrence.id]
			occurrence
			if list.SortStrings([for field, _ in measured {field}]) != ["attributeKey", "hit"] {
				error("lookup evidence must contain exactly the measured key and hit")
			}
			if measured.attributeKey != occurrence.attributeKey {
				error("measured lookup key does not match observed occurrence")
			}
			lookup: {
				if measured.hit == true {state: "bound"}
				if measured.hit == false {state: "unbound"}
				state!: "bound" | "unbound"
			}
		},
	]
})
