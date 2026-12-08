// SPDX-License-Identifier: Apache-2.0

package registry

import "struct"

#Requirement: "required" | "recommended" | "opt_in" | {
	conditionally_required: string & !=""
}

#ScalarType:   "string" | "int" | "boolean" | "double"
#Int64:        int & >=-9223372036854775808 & <=9223372036854775807
#FiniteDouble: number & >=-1.7976931348623157e308 & <=1.7976931348623157e308
#ScalarExamples: (string | bool | number) | [...(string | bool | number)]

#ExamplesByType: {
	string: string | [...string]
	int: #Int64 | [...#Int64]
	boolean: bool | [...bool]
	double: #FiniteDouble | [...#FiniteDouble]
}

#Attribute: {
	type:      #ScalarType
	stability: "stable" | "development"
	brief:     string & !=""
	note?:     string
	examples?: #ExamplesByType[type]
}

#Reference: {
	requirement_level: #Requirement
	note?:             string
	examples?:         #ScalarExamples
}

#Instrument:        "counter" | "updowncounter" | "gauge" | "histogram"
#SignalRequirement: "recommended" | "opt_in"

#Metric: {
	instrument:         #Instrument
	unit:               string & !=""
	stability:          "stable" | "development"
	brief:              string & !=""
	requirement_level?: #SignalRequirement
	attributes: [string]: #Reference
}

registry: {
	attributes: [string]: #Attribute
	metrics: struct.MinFields(1) & {[string]: #Metric}
}

output: {
	for metricName, metric in registry.metrics {
		(metricName): {
			name:       metricName
			instrument: metric.instrument
			unit:       metric.unit
			stability:  metric.stability
			brief:      metric.brief
			if metric.requirement_level != _|_ {
				requirement_level: metric.requirement_level
			}
			if metric.requirement_level == _|_ {
				requirement_level: "recommended"
			}
			attributes: {
				for key, ref in metric.attributes {
					let base = registry.attributes[key]
					(key): {
						type:              base.type
						stability:         base.stability
						brief:             base.brief
						requirement_level: ref.requirement_level

						// An approved reference refinement replaces only this field.
						// The canonical definition is left intact.
						if ref.note != _|_ {
							note: ref.note
						}
						if ref.note == _|_ && base.note != _|_ {
							note: base.note
						}
						if ref.examples != _|_ {
							examples: ref.examples
						}
						if ref.examples == _|_ && base.examples != _|_ {
							examples: base.examples
						}
						examples?: #ExamplesByType[base.type]
					}
				}
			}
		}
	}
}
