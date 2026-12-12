// SPDX-License-Identifier: Apache-2.0

package registry

oldURL:  "https://example.test/leaf/1.0.0"
newURL:  "https://example.test/leaf/1.1.0"
baseUse: {type: "string", brief: "Required brief.", stability: "development", requirement_level: "required", provenance: source: oldURL}
controlled: [
	{old: {}, use: {}, new: {note: "Replacement note."}},
	{old: {}, use: {note: ""}, new: {note: "Replacement note."}},
	{old: {note: "Original note."}, use: {}, new: {note: "Replacement note."}},
	{old: {note: ""}, use: {note: ""}, new: {note: "Replacement note."}},
	{
		old: {annotations: {code_generation: {exclude: false}, value: {unbounded_size: true}}}
		use: {annotations: {value: {unbounded_size: true}, code_generation: {exclude: false}}}
		new: {annotations: {value: {unbounded_size: false}, code_generation: {exclude: true}}}
	},
]
rebindingPresence: [for c in controlled {
	(#RebindMetricAttribute & {
		key:      "test.attr"
		use:      baseUse & c.use
		original: {schema_url: oldURL, attributes: "test.attr": {visible: true, definition: {type: "string", brief: "Required brief.", stability: "development"} & c.old}}
		selected: {schema_url: newURL, attributes: "test.attr": {visible: true, definition: {type: "string", brief: "Required brief.", stability: "stable"} & c.new}}
	}).value
}]
