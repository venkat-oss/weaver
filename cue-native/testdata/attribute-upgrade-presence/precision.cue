// SPDX-License-Identifier: Apache-2.0

package registry

oldURL:  "https://example.test/leaf/1.0.0"
newURL:  "https://example.test/leaf/1.1.0"
base:    {brief: "Required brief.", note: "Original note.", stability: "development"}
baseUse: base & {requirement_level: "required", provenance: source: oldURL}
controlled: [
	{attrType: "any", old: 9007199254740993, use: 9007199254740993, selectedExamples: 9},
	{attrType: "any", old: 9007199254740993, use: 9007199254740993.0, selectedExamples: 9},
	{attrType: "any", old: 9007199254740993.00, use: 9007199254740993.0, selectedExamples: 9},
	{attrType: "any", old: 9007199254740993e0, use: 9007199254740993, selectedExamples: 9},
	{attrType: "double[]", old: [[9007199254740993]], use: [[9007199254740993.0]], selectedExamples: [[9.0]]},
]
precision: [for c in controlled {
	(#RebindMetricAttribute & {
		key:      "test.attr"
		use:      baseUse & {type: c.attrType, examples: c.use}
		original: {schema_url: oldURL, attributes: "test.attr": {visible: true, definition: base & {type: c.attrType, examples: c.old}}}
		selected: {schema_url: newURL, attributes: "test.attr": {visible: true, definition: {type: c.attrType, brief: "Required brief.", stability: "stable", examples: c.selectedExamples}}}
	}).value
}]
