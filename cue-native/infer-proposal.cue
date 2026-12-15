@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package inference

import "list"

#ObservationType: "boolean" | "int" | "double" | "string" |
	"boolean[]" | "int[]" | "double[]" | "string[]"
let Int64 = int & >=-9223372036854775808 & <=9223372036854775807

// Inference has not supplied semantic requirements or documentation.
#DelimitedObservation: {
	brief:     ""
	stability: "development"
}
#InferredAttribute: {
	#DelimitedObservation...
	key:  string & !=""
	type: #ObservationType
	if type == "boolean" {
		examples?: bool | ([bool, bool, ...bool] & list.MaxItems(5) & list.UniqueItems())
	}
	if type == "int" {
		examples?: Int64 | ([Int64, Int64, ...Int64] & list.MaxItems(5) & list.UniqueItems())
	}
	if type == "double" {
		examples?: float | ([float, float, ...float] & list.MaxItems(5) & list.UniqueItems())
	}
	if type == "string" {
		examples?: string | ([string, string, ...string] & list.MaxItems(5) & list.UniqueItems())
	}
}
#InferredBinding: {ref: string & !=""}
#InferredSignal: {
	#DelimitedObservation...
	attributes?: [...#InferredBinding]
}
#InferredEvent: {
	#InferredSignal...
	name: string & !=""
}
#InferredMetric: {
	#InferredSignal...
	name:       string & !=""
	instrument: "counter" | "updowncounter" | "gauge" | "histogram"
	unit:       string
}
#InferredSpan: {
	#InferredSignal...
	type: string & !=""
	kind: "internal" | "server" | "client" | "producer" | "consumer"
	name: note: type
}
#InferredDefinition: {
	file_format: "definition/2"
	attributes?: [...#InferredAttribute]
	events?: [...#InferredEvent]
	metrics?: [...#InferredMetric]
	spans?: [...#InferredSpan]
}

#InferenceProposal: {
	format:     "weaver.cue/inferred/1"
	definition: #InferredDefinition
	let document = definition
	_attributeKeys: [
		if document.attributes != _|_ for row in document.attributes {row.key},
	] & list.UniqueItems()
	_eventIDs: [
		if document.events != _|_ for row in document.events {row.name},
	] & list.UniqueItems()
	_metricIDs: [
		if document.metrics != _|_ for row in document.metrics {row.name},
	] & list.UniqueItems()
	_spanIDs: [
		if document.spans != _|_ for row in document.spans {row.type},
	] & list.UniqueItems()
	_references: [
		for kind, signals in document if kind == "events" || kind == "metrics" || kind == "spans"
		for row in signals
		if row.attributes != _|_ {
			let keys = [for attribute in row.attributes {attribute.ref}]
			true & list.UniqueItems(keys) & (len([for key in keys if !list.Contains(_attributeKeys, key) {key}]) == 0)
		},
	]
}
