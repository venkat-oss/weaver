@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"encoding/json"
	"list"
	"strings"
)

#MetricRename: {
	from: string & !=""
	to:   string & !="" & !=from
}

#RegistryEvolution: {
	mapping_version: "weaver.cue/evolution/1"
	baseline:        #SchemaURL
	head:            #SchemaURL & !=baseline
} & ({
	mode:                            "reversible" | "rollout_only"
	metric_renames:                  [#MetricRename, ...#MetricRename]
	jvm_thread_daemon_rename?:       _|_
	metric_opt_in_binding_addition?: _|_
	rpc_request_metadata_fan_in?:    _|_
	span_attribute_rename?:          _|_
	histogram_coarsening?:           _|_
	integer_gauge_widening?:         _|_
} | {
	mode:                            "rollout_only"
	metric_renames?:                 _|_
	histogram_coarsening:            #HistogramCoarsening
	jvm_thread_daemon_rename?:       _|_
	metric_opt_in_binding_addition?: _|_
	rpc_request_metadata_fan_in?:    _|_
	span_attribute_rename?:          _|_
	integer_gauge_widening?:         _|_
} | {
	mode:                            "conditionally_reversible"
	metric_renames?:                 _|_
	histogram_coarsening?:           _|_
	integer_gauge_widening:          #IntegerGaugeWidening
	jvm_thread_daemon_rename?:       _|_
	metric_opt_in_binding_addition?: _|_
	rpc_request_metadata_fan_in?:    _|_
	span_attribute_rename?:          _|_
} | {
	mode:                            "reversible"
	baseline:                        "https://opentelemetry.io/schemas/1.29.0"
	head:                            "https://opentelemetry.io/schemas/1.30.0"
	span_attribute_rename:           #CodeLocationNames
	metric_renames?:                 _|_
	histogram_coarsening?:           _|_
	integer_gauge_widening?:         _|_
	jvm_thread_daemon_rename?:       _|_
	metric_opt_in_binding_addition?: _|_
	rpc_request_metadata_fan_in?:    _|_
} | {
	mode:                            "rollout_only"
	baseline:                        "https://opentelemetry.io/schemas/1.38.0"
	head:                            "https://opentelemetry.io/schemas/1.39.0"
	metric_renames?:                 _|_
	histogram_coarsening?:           _|_
	integer_gauge_widening?:         _|_
	span_attribute_rename?:          _|_
	jvm_thread_daemon_rename?:       _|_
	metric_opt_in_binding_addition?: _|_
	rpc_request_metadata_fan_in:     #RPCRequestMetadataTemplateNames
} | {
	mode:                            "conditionally_reversible"
	baseline:                        "https://opentelemetry.io/schemas/1.22.0"
	head:                            "https://opentelemetry.io/schemas/1.23.0"
	metric_renames?:                 _|_
	histogram_coarsening?:           _|_
	integer_gauge_widening?:         _|_
	span_attribute_rename?:          _|_
	jvm_thread_daemon_rename:        #JVMThreadDaemonMapping
	metric_opt_in_binding_addition?: _|_
	rpc_request_metadata_fan_in?:    _|_
} | {
	mode:                           "conditionally_reversible"
	metric_renames?:                _|_
	span_attribute_rename?:         _|_
	histogram_coarsening?:          _|_
	integer_gauge_widening?:        _|_
	rpc_request_metadata_fan_in?:   _|_
	jvm_thread_daemon_rename?:      _|_
	metric_opt_in_binding_addition: #MetricOptInBindingAddition
}) & ({
	mode: "reversible"
} | {
	mode: "rollout_only" | "conditionally_reversible"
	rollout: {
		reason:     string & !=""
		checkpoint: string & !=""
	}
})

// Normalize legacy mapping presence once. Keep the v1 authored map and
// projected report unchanged; mode describes inverse availability, not the
// identity of the transformation.
#MetricEvolutionOperationKind: "metric_rename" | "histogram_coarsen" | "integer_gauge_widen"
#EvolutionOperationKind:       #MetricEvolutionOperationKind | "span_attribute_rename" | "rpc_request_metadata_fan_in" | "jvm_thread_daemon_rename" | "metric_opt_in_binding_addition"
#MetricEvolutionOperation: {
	kind: #MetricEvolutionOperationKind
} & ({
	kind: "metric_rename"
	mode: "reversible" | "rollout_only"
} | {
	kind: "histogram_coarsen"
	mode: "rollout_only"
} | {
	kind: "integer_gauge_widen"
	mode: "conditionally_reversible"
})

// The authored mapping is already a mutually exclusive union. Compute the
// normalized tag forward from its present operation field, rather than
// making dependent batch policies back-propagate into a second union.
let operationFields = {
	metric_opt_in_binding_addition: "metric_opt_in_binding_addition"
	metric_renames:                 "metric_rename"
	histogram_coarsening:           "histogram_coarsen"
	integer_gauge_widening:         "integer_gauge_widen"
	span_attribute_rename:          "span_attribute_rename"
	rpc_request_metadata_fan_in:    "rpc_request_metadata_fan_in"
	jvm_thread_daemon_rename:       "jvm_thread_daemon_rename"
}
let operationKinds = [for field, kind in operationFields
for present, _ in evolutionMapping if present == field {
	kind...
}] & list.MinItems(1) & list.MaxItems(1)
_evolutionOperation: {
	kind: #EvolutionOperationKind & operationKinds[0]
	mode: evolutionMapping.mode
}

// Both snapshots must pass resolution separately. This admission model only
// covers local metric changes and one scoped span-attribute rename.
evolutionBaseline:              #ResolvedRegistry
evolutionHead:                  #ResolvedRegistry
evolutionMapping:               #RegistryEvolution
_evolutionBaselineDependencies: [] & evolutionBaseline.dependencies.direct
_evolutionHeadDependencies:     [] & evolutionHead.dependencies.direct
_unsupportedEvolutionGroupInputs: [
	for side in [evolutionBaseline, evolutionHead]
	for k, val in side if k == "attribute_groups" || k == "metric_attribute_entries"
	for _, item in val {
		close(item)...
	},
]
_unsupportedEvolutionMetricRefinements: [
	for side in [evolutionBaseline, evolutionHead]
	for k, val in side.refinements if k == "metrics"
	for _, item in val {
		close(item)...
	},
]
_oldMetricNames: [for name, _ in evolutionBaseline.metrics {
	name...
}]
_newMetricNames: [for name, _ in evolutionHead.metrics {
	name...
}]
_mappingBaseline:  (#ReleaseURL & {url: evolutionMapping.baseline})
_mappingHead:      (#ReleaseURL & {url: evolutionMapping.head})
_evolutionLineage: _mappingBaseline.family & _mappingHead.family
_evolutionIncreases: true & (
	_mappingHead.numbers[0] > _mappingBaseline.numbers[0] ||
		(_mappingHead.numbers[0] == _mappingBaseline.numbers[0] && _mappingHead.numbers[1] > _mappingBaseline.numbers[1]) ||
		(_mappingHead.numbers[0] == _mappingBaseline.numbers[0] && _mappingHead.numbers[1] == _mappingBaseline.numbers[1] && _mappingHead.numbers[2] > _mappingBaseline.numbers[2]))

_metricRenames: [
	for k, v in evolutionMapping if k == "metric_renames" for rename in v {
		close(rename)...
	},
]
_metricRenameChecks: [
	for rename in _metricRenames {
		let before = evolutionBaseline.metrics[rename.from]
		let after = evolutionHead.metrics[rename.to]
		sourceExists:  true & list.Contains(_oldMetricNames, rename.from)
		targetExists:  true & list.Contains(_newMetricNames, rename.to)
		targetIsNew:   false & list.Contains(_oldMetricNames, rename.to)
		sourceRemoved: false & list.Contains(_newMetricNames, rename.from)
		// A rename alone must preserve units, kind, attributes, associations,
		// and effective behavior. Treat all other definition changes as out of scope.
		sameDefinition: true & (
			{for k, v in before if k != "name" {
				(k): v...
			}} ==
				{for k, v in after if k != "name" {
					(k): v...
				}})
		sameRequirementPresence: true & (
			evolutionBaseline.explicit_requirements.metrics[rename.from] ==
				evolutionHead.explicit_requirements.metrics[rename.to])
	},
]

// Consume each mapped endpoint exactly once. The remaining canonical metrics
// and their authored requirement presence must match, including their keys.
_jvmThreadEvolution:    _evolutionOperation.kind == "jvm_thread_daemon_rename"
_optInBindingEvolution: _evolutionOperation.kind == "metric_opt_in_binding_addition"
let affectedMetricBindings = [
	if _jvmThreadEvolution {"jvm.thread.count"},
	if _optInBindingEvolution {
		evolutionMapping.metric_opt_in_binding_addition.metric...
	},
]
_unmappedEvolutionMetrics: {
	baseline: {for name, value in evolutionBaseline.metrics
	if !list.Contains([for rename in _metricRenames {
		rename.from...
	}], name) && !list.Contains(affectedMetricBindings, name) {
		(name): value...
	}}
	head: {for name, value in evolutionHead.metrics
	if !list.Contains([for rename in _metricRenames {
		rename.to...
	}], name) && !list.Contains(affectedMetricBindings, name) {
		(name): value...
	}}
}
_unmappedEvolutionRequirements: {
	baseline: {for name, value in evolutionBaseline.explicit_requirements.metrics
	if !list.Contains([for rename in _metricRenames {
		rename.from...
	}], name) {
		(name): value...
	}}
	head: {for name, value in evolutionHead.explicit_requirements.metrics
	if !list.Contains([for rename in _metricRenames {
		rename.to...
	}], name) {
		(name): value...
	}}
}

// The only renamed canonical fields are the metric keys and the release pin.
// Compare all other fields, including optional authored data, rather than
// maintaining a list of supported signal kinds that could become stale.
#UnmappedEvolutionFields: {
	snapshot:           #ResolvedRegistry
	omit_attributes:    bool
	omit_enum_presence: *false | bool
	fields: {
		for k, v in snapshot if k != "attributes" || !omit_attributes if k != "explicit_enum_values" || !omit_enum_presence if k != "metrics" && k != "explicit_requirements" && k != "publication" && k != "dependencies" {
			(k): v...
		}
		publication: {for k, v in snapshot.publication if k != "schema_url" {
			(k): v...
		}}
		explicit_requirements: {for k, v in snapshot.explicit_requirements if k != "metrics" {
			(k): v...
		}}
		dependencies: {
			for key, value in snapshot.dependencies if key != "observed" {
				(key): value...
			}

			// Observation of the root itself changes key with the release URL.
			root: snapshot.dependencies.observed[snapshot.publication.schema_url]
			observed: {for url, deps in snapshot.dependencies.observed if url != snapshot.publication.schema_url {
				(url): deps...
			}}
		}
	}
}
_attributeEvolution: _evolutionOperation.kind == "span_attribute_rename" || _evolutionOperation.kind == "rpc_request_metadata_fan_in" || _jvmThreadEvolution || _optInBindingEvolution

_evolutionBaselineFields: (#UnmappedEvolutionFields & {snapshot: evolutionBaseline, omit_attributes: _attributeEvolution, omit_enum_presence: _jvmThreadEvolution}).fields
_evolutionHeadFields:     (#UnmappedEvolutionFields & {snapshot: evolutionHead, omit_attributes: _attributeEvolution, omit_enum_presence: _jvmThreadEvolution}).fields

_rolloutReady: bool
if evolutionMapping.mode == "reversible" {
	_rolloutReady: true
}
if evolutionMapping.mode != "reversible" {
	// Exporting a record must require the concrete rollout metadata too,
	// not only exporting the plan that displays it.
	_rolloutReady: (len(evolutionMapping.rollout.reason) > 0) &
		(len(evolutionMapping.rollout.checkpoint) > 0)
}

_evolutionReady: _rolloutReady &
	(evolutionMapping.baseline == evolutionBaseline.publication.schema_url) &
	(evolutionMapping.head == evolutionHead.publication.schema_url) &
	(_evolutionLineage != "") & _evolutionIncreases &
	(len(_evolutionBaselineDependencies) == 0) & (len(_evolutionHeadDependencies) == 0) &
	(len(_unsupportedEvolutionGroupInputs) == 0) &
	(len(_unsupportedEvolutionMetricRefinements) == 0) &
	list.UniqueItems([for change in _metricRenames {
		change.from...
	}]) &
	list.UniqueItems([for change in _metricRenames {
		change.to...
	}]) &
	(close(_unmappedEvolutionMetrics.baseline) == close(_unmappedEvolutionMetrics.head)) &
	(close(_unmappedEvolutionRequirements.baseline) == close(_unmappedEvolutionRequirements.head)) &
	(close(_evolutionBaselineFields) == close(_evolutionHeadFields)) &
	!list.Contains([for c in _metricRenameChecks {
		c.sourceExists && c.targetExists && !c.targetIsNew && !c.sourceRemoved &&
			c.sameDefinition && c.sameRequirementPresence
	}], false) & _payloadMappingReady

evolutionPlan: {
	mapping_version: string
	if _evolutionReady {
		// Reference the admission result from the exported value as well as vet.
		//
		mapping_version: evolutionMapping.mapping_version...
		mode:            _evolutionOperation.mode
		from:            evolutionMapping.baseline
		to:              evolutionMapping.head
		if _evolutionOperation.kind == "metric_rename" {
			mapped_metrics: len(_metricRenameChecks)
			forward: {for change in _metricRenames {
				(change.from): change.to...
			}}
		}
		if _evolutionOperation.kind == "histogram_coarsen" {
			mapped_metrics:       1
			histogram_coarsening: evolutionMapping.histogram_coarsening
		}
		if _evolutionOperation.kind == "integer_gauge_widen" {
			mapped_metrics:             1
			integer_gauge_widening:     evolutionMapping.integer_gauge_widening
			inverse_scope:              "only_values_in_int32_range"
			inverse_domain:             {minimum: int32Minimum, maximum: int32Maximum}
			deployment_rollback_proven: false
		}
		if _evolutionOperation.kind == "metric_rename" && evolutionMapping.mode == "reversible" {
			reverse: {for change in _metricRenames {
				(change.to): change.from...
			}}
		}
		if _evolutionOperation.kind == "span_attribute_rename" {
			operation: close({
				kind:    "span_attribute_rename"
				scope:   "bounded_code_location_span_envelope"
				forward: evolutionMapping.span_attribute_rename...
				reverse: {for edge in _codeLocationPlan.edges {
					(edge.to): edge.from...
				}}
				inverse_scope:              "total_on_declared_record_domain"
				deployment_rollback_proven: false
			})...
		}
		if _evolutionOperation.kind == "rpc_request_metadata_fan_in" {
			operation: close({
				kind:                       "rpc_request_metadata_fan_in"
				scope:                      "bounded_rpc_request_metadata_projection"
				forward:                    evolutionMapping.rpc_request_metadata_fan_in...
				inverse_scope:              "none"
				reconstruction_requires:    "independently_retained_old_key_per_instance"
				deployment_rollback_proven: false
			})...
		}
		if _jvmThreadEvolution {
			operation: close({
				kind:    "jvm_thread_daemon_rename"
				scope:   evolutionMapping.jvm_thread_daemon_rename.apply_to_metrics...
				forward: evolutionMapping.jvm_thread_daemon_rename.attribute_map...
				reverse: {for key, val in evolutionMapping.jvm_thread_daemon_rename.attribute_map {
					(val): key...
				}}
				inverse_scope:              "only_records_without_jvm_thread_state"
				deployment_rollback_proven: false
			})...
		}
		if _optInBindingEvolution {
			operation: close({
				kind:                       "metric_opt_in_binding_addition"
				scope:                      "bounded_delta_histogram_point"
				binding:                    evolutionMapping.metric_opt_in_binding_addition...
				inverse_scope:              "only_records_without_added_binding"
				deployment_rollback_proven: false
			})...
		}
		if evolutionMapping.mode != "reversible" {
			rollout: evolutionMapping.rollout
		}
	}

}

// Renames carry an opaque payload unchanged. Operations that transform data
// must validate their own narrower payload schema separately.
#EvolutionJSON: null | bool | number | string | [...#EvolutionJSON] | {[string]: #EvolutionJSON}
#MetricEnvelope: {
	schema_url: #SchemaURL
	metric:     string & !=""
	payload:    #EvolutionJSON
}

// The CLI supplies exactly one untouched JSON record. Explicit span records
// use a closed tagged envelope; untagged records keep their prior metric shape.
_hostSpanRecordReady:  *true | bool
evolutionRecordInput?: _
evolutionRecordRoute?: "metric" | "span_attribute_rename"
if evolutionRecordInput != _|_ {
	let tags = [for key, value in evolutionRecordInput if key == "kind" {
		// This value is caller-supplied; the route below accepts only a known scalar tag.
		value...
	}]
	if len(tags) == 0 {
		evolutionRecordRoute: "metric"
		evolutionRecord:      evolutionRecordInput...
	}
	if len(tags) == 1 {
		evolutionRecordRoute: ("span_attribute_rename" & tags[0])...
		let tagged = evolutionRecordInput & close({
			kind!:      "span_attribute_rename"
			direction!: "forward" | "reverse"
			value!:     #CodeLocationSpan...
		})
		_hostSpanRecordReady: true & (len(json.Marshal(tagged)) > 0) &
			(list.SortStrings([for key, _ in evolutionRecordInput {
				key...
			}]) == ["direction", "kind", "value"])
		evolutionSpanRecord: {
			direction: tagged.direction...
			value:     tagged.value...
		}
	}
}
evolutionRecord?: {
	direction: "forward" | "reverse"
	value:     #MetricEnvelope
}
if evolutionRecord != _|_ && _evolutionReady {
	_metricEvolutionRecord: (#MetricEvolutionOperation & _evolutionOperation)...
	_evolvingMetric:        (#MetricEnvelope & evolutionRecord.value)...
	if evolutionRecord.direction == "forward" {
		_evolvingMetric: {
			schema_url: evolutionPlan.from...
		}
		if _evolutionOperation.kind == "metric_rename" {
			evolvedMetric: (#MetricEnvelope & {
				schema_url: evolutionPlan.to...
				metric:     evolutionPlan.forward[_evolvingMetric.metric]...
				payload:    _evolvingMetric.payload...
			})...
		}
		if _evolutionOperation.kind == "histogram_coarsen" {
			_coarsening: evolutionMapping.histogram_coarsening...
			_evolvingMetric: {
				metric: _coarsening.metric...
			}
			evolvedMetric: {
				schema_url: evolutionPlan.to...
				metric:     _coarsening.metric...
				payload: (#CoarsenedHistogram & {
					mapping: _coarsening...
					before:  _evolvingMetric.payload...
				}).after...
			}
		}
	}
	if evolutionRecord.direction == "reverse" && _evolutionOperation.kind == "metric_rename" && evolutionPlan.mode == "reversible" {
		_evolvingMetric: {
			schema_url: evolutionPlan.to...
		}
		evolvedMetric: (#MetricEnvelope & {
			schema_url: evolutionPlan.from...
			metric:     evolutionPlan.reverse[_evolvingMetric.metric]...
			payload:    _evolvingMetric.payload...
		})...
	}
	if _evolutionOperation.kind == "integer_gauge_widen" {
		let change = evolutionMapping.integer_gauge_widening
		_evolvingMetric: {
			metric: change.metric...
		}
		if evolutionRecord.direction == "forward" {
			let point = _evolvingMetric.payload & #Int32GaugePoint
			evolvedMetric: (#MetricEnvelope & {
				schema_url: evolutionPlan.to...
				metric:     change.metric...
				payload:    (#Int64GaugePoint & point)...
			})...
		}
		if evolutionRecord.direction == "reverse" {
			_evolvingMetric: {
				schema_url: evolutionPlan.to...
			}
			let point = _evolvingMetric.payload & #Int64GaugePoint
			evolvedMetric: (#MetricEnvelope & {
				schema_url: evolutionPlan.from...
				metric:     change.metric...
				payload:    (#Int32GaugePoint & point)...
			})...
		}
	}
}

if _evolutionOperation.kind == "span_attribute_rename" {
	evolutionRecord?: _|_
}

if evolutionRecord != _|_ {
	if evolutionRecord.direction == "reverse" {
		_evolutionRollbackMode: (("reversible" | "conditionally_reversible") & evolutionMapping.mode)...
	}
}

// Fixture contract for non-empty delta points with explicit bounds and no
// exemplars. This is narrower than OTLP and does not claim runtime admission.
#HistogramBounds: [...number] & list.MaxItems(64)
#HistogramPoint: {
	temporality:     "delta"
	start_unix_nano: int & >=0
	time_unix_nano:  int & >start_unix_nano
	attributes:      {[string]: string}
	bounds!:         #HistogramBounds
	bucket_counts:   [int & >=0, ...int & >=0] & list.MinItems(len(bounds)+1) & list.MaxItems(len(bounds)+1)
	count!:          int & >0 & list.Sum(bucket_counts)
	sum:             number
	min:             number
	max:             number & >=min
}
#HistogramCoarsening: {
	metric:      string & !=""
	from_bounds: #HistogramBounds & list.MinItems(1)
	to_bounds:   #HistogramBounds & list.MaxItems(len(from_bounds)-1)
}

// The record and batch paths use the same loss-aware transform.
#CoarsenedHistogram: {
	mapping: #HistogramCoarsening
	before:  #HistogramPoint & {bounds!: mapping.from_bounds}
	// End indices for each target interval, followed by the old +Inf
	// bucket. Each old bucket contributes exactly once.
	let ends = list.Concat([[for bound in mapping.to_bounds
	for i, original in mapping.from_bounds if original == bound {
		i...
	}], [len(mapping.from_bounds)]])
	after: #HistogramPoint & {
		for k, v in before if k != "bounds" && k != "bucket_counts" {
			(k): v...
		}
		bounds: mapping.to_bounds
		bucket_counts: [
			for i, end in ends {
				let start = list.Concat([[-1], ends])[i] + 1
				list.Sum(before.bucket_counts[start : end+1])
			},
		]
	}
}
_payloadMappingReady: bool
if _evolutionOperation.kind == "metric_rename" {
	_payloadMappingReady: true
}
if _evolutionOperation.kind == "histogram_coarsen" {
	let change = evolutionMapping.histogram_coarsening
	let before = evolutionBaseline.metrics[change.metric]
	let after = evolutionHead.metrics[change.metric]
	_payloadMappingReady: true &
		(before.instrument == "histogram") & (before == after) &
		(evolutionBaseline.explicit_requirements.metrics[change.metric] ==
			evolutionHead.explicit_requirements.metrics[change.metric]) &
		!list.Contains([for bounds in [change.from_bounds, change.to_bounds]
		for i, bound in bounds if i > 0 {bound > bounds[i-1]}], false) &
		!list.Contains([for bound in change.to_bounds {list.Contains(change.from_bounds, bound)}], false)
}

// The semantic registry does not assign value widths to gauges. This is an
// explicit, narrower payload contract. No OTLP or storage behavior is implied.
let int32Minimum = -2147483648
let int32Maximum = 2147483647
#Int32: #Int64 & >=int32Minimum & <=int32Maximum
#Int64GaugePoint: {
	time_unix_nano: #Int64 & >=0
	attributes:     {[string]: string}
	value:          #Int64
}
#Int32GaugePoint: {
	#Int64GaugePoint...
	value: #Int32
}
#IntegerGaugeWidening: {
	metric:    string & !=""
	from_type: "int32"
	to_type:   "int64"
}
if _evolutionOperation.kind == "integer_gauge_widen" {
	let change = evolutionMapping.integer_gauge_widening
	let before = evolutionBaseline.metrics[change.metric]
	let after = evolutionHead.metrics[change.metric]
	_payloadMappingReady: true &
		(before.instrument == "gauge") & (before == after) &
		(evolutionBaseline.explicit_requirements.metrics[change.metric] ==
			evolutionHead.explicit_requirements.metrics[change.metric])
}

#DisjointAttributeRenames: {
	edges!: [#AttributeRenameEdge, ...#AttributeRenameEdge] & list.MaxItems(16)
	_origins: [for edge in edges {
		edge.from...
	}]
	_targets: [for edge in edges {
		edge.to...
	}]
	if !list.UniqueItems(_origins) || !list.UniqueItems(_targets) {
		error("attribute rename endpoints must each be unique (fan-in is not reversible)")
	}
	if len([for origin in _origins if list.Contains(_targets, origin) {
		origin...
	}]) > 0 {
		error("attribute rename source and target namespaces must be disjoint")
	}
}
#AttributeRenameEdge: {
	from!: string & !=""
	to!:   string & !=""
}
#CodeLocationNames: {
	"code.function"!: "code.function.name"
	"code.filepath"!: "code.file.path"
	"code.lineno"!:   "code.line.number"
	"code.column"!:   "code.column.number"
}
#CodeLocationTypes: {
	"code.function": "string"
	"code.filepath": "string"
	"code.lineno":   "int64"
	"code.column":   "int64"
}
#CodeLocationCatalogTypes: {
	for name, kind in #CodeLocationTypes {
		if kind == "string" {(name): "string"}
		if kind == "int64" {(name): "int"}
	}
}
#ExactSpanAttributeValue: {
	kind!:  "string"
	value!: string
} | {
	kind!:  "int64"
	value!: #Int64
}
#CodeLocationSpan: {
	schema_url!: #SchemaURL
	// This is a typed fixture envelope, not raw OTLP. Identity and unsigned
	// integer timestamps are carried as values with no interpolation.
	trace_id!:       string & =~"^[a-f0-9]{32}$"
	span_id!:        string & =~"^[a-f0-9]{16}$"
	time_unix_nano!: int & >=0 & <=18446744073709551615
	attributes!:     [...{key!: string & !="", value!: #ExactSpanAttributeValue}] & list.MaxItems(64)
}

// Anchor this record transform in the same snapshot + mapping authority as
// metric evolution. Inputs are a deliberately scoped registry pair; unrelated
// 1.30 changes cannot pass the ordinary unchanged-fields barrier.
evolutionSpanRecord?: {
	direction!: "forward" | "reverse"
	value!:     #CodeLocationSpan
}
if _evolutionOperation.kind != "span_attribute_rename" {
	evolutionSpanRecord?: _|_
}
if _evolutionOperation.kind == "span_attribute_rename" {
	_payloadMappingReady: (true & _codeLocationCatalogReady)...
	_codeLocationCatalogReady: true & (
		len(evolutionBaseline.spans) == 0 &&
			len(evolutionHead.spans) == 0 &&
			len([for row in evolutionBaseline.metrics if len(row.attributes) != 0 {
				close(row)...
			}]) == 0 &&
			len([for row in evolutionHead.metrics if len(row.attributes) != 0 {
				close(row)...
			}]) == 0 &&
			len(evolutionBaseline.events) == 0 && len(evolutionHead.events) == 0 &&
			len(evolutionBaseline.entities) == 0 && len(evolutionHead.entities) == 0 &&
			close(_codeLocationExpectedCatalog) == close(evolutionHead.attributes) &&
			list.Contains([for name, _ in evolutionBaseline.attributes.local {
				name...
			}], "code.stacktrace") &&
			evolutionBaseline.attributes.local["code.stacktrace"].type == "string")
	_codeLocationExpectedCatalog: {
		for section, attributes in evolutionBaseline.attributes {
			(section): {
				for key, def in attributes {
					let mapped = [for edge in _codeLocationPlan.edges if edge.from == key {
						edge.to...
					}]
					if len(mapped) == 0 {
						(key): def...
					}
					if len(mapped) == 1 {
						(mapped[0]): def...
					}
				}
			}
		}
	}
	_codeLocationEndpointGuard: true & (
		[for edge in _codeLocationPlan.edges {
			evolutionBaseline.attributes.local[edge.from].type == (#CodeLocationCatalogTypes[edge.from]) &&
				!list.Contains([for name, _ in evolutionBaseline.attributes.local {
					name...
				}], edge.to)
		}] == [for _ in _codeLocationPlan.edges {true}])
	_payloadMappingReady: _codeLocationEndpointGuard...
}
_codeLocationPlan: _
if _evolutionOperation.kind == "span_attribute_rename" {
	_codeLocationPlan: (#DisjointAttributeRenames & {
		edges: [for old, next in evolutionMapping.span_attribute_rename {{from: old, to: next}}]
	})...
}

if _evolutionOperation.kind == "span_attribute_rename" && evolutionSpanRecord != _|_ && _evolutionReady && _hostSpanRecordReady {
	_codeLocationRoute: {
		from: #SchemaURL...
		to:   #SchemaURL...
		names: [string]: string
		types: [string]: "string" | "int64"
		forbidden: [...string]
		if evolutionSpanRecord.direction == "forward" {
			from:  evolutionPlan.from...
			to:    evolutionPlan.to...
			names: evolutionMapping.span_attribute_rename...
			types: #CodeLocationTypes...
			forbidden: [for edge in _codeLocationPlan.edges {
				edge.to...
			}]
		}
		if evolutionSpanRecord.direction == "reverse" {
			from: evolutionPlan.to...
			to:   evolutionPlan.from...
			names: {for edge in _codeLocationPlan.edges {
				(edge.to): edge.from...
			}}
			types: {for edge in _codeLocationPlan.edges {
				(edge.to): #CodeLocationTypes[edge.from]...
			}}
			forbidden: [for edge in _codeLocationPlan.edges {
				edge.from...
			}]
		}
	}
	_codeLocationInput: (#CodeLocationSpan & evolutionSpanRecord.value & {
		schema_url: _codeLocationRoute.from...
	})...
	_codeLocationKeys: [for attribute in _codeLocationInput.attributes {
		attribute.key...
	}]
	evolvedSpan: (#CodeLocationSpan & {
		if !list.UniqueItems(_codeLocationKeys) {
			error("duplicate span attribute key")
		}
		for key in _codeLocationKeys if list.Contains(_codeLocationRoute.forbidden, key) {
			error("attribute \(key) belongs to the opposite schema in the requested direction")
		}

		// This projection is NOT the full 1.29 → 1.30 schema transform.
		// Do not relabel records with unrelated or unsupported edits.
		let inputKeys = [for key, _ in _codeLocationRoute.types {
			key...
		}]
		for attribute in _codeLocationInput.attributes
		if !list.Contains(inputKeys, attribute.key) && !list.Contains(_codeLocationRoute.forbidden, attribute.key) {
			if attribute.key != "code.stacktrace" {
				error("unqualified attribute \(attribute.key) in scoped code-location record")
			}
			if attribute.key == "code.stacktrace" && attribute.value.kind != "string" {
				error("code.stacktrace must remain a string")
			}
		}
		for attribute in _codeLocationInput.attributes {
			for expectedKey, expectedType in _codeLocationRoute.types if attribute.key == expectedKey {
				if attribute.value.kind != expectedType {
					error("attribute \(attribute.key) requires \(expectedType) under this mapping")
				}
			}
		}

		schema_url:     _codeLocationRoute.to...
		trace_id:       _codeLocationInput.trace_id...
		span_id:        _codeLocationInput.span_id...
		time_unix_nano: _codeLocationInput.time_unix_nano...
		attributes: [for attribute in _codeLocationInput.attributes {
			let destination = [for old, next in _codeLocationRoute.names if attribute.key == old {
				next...
			}]
			if len(destination) == 0 {
				key: attribute.key...
			}
			if len(destination) == 1 {
				key: destination[0]...
			}
			value: attribute.value
		}]
	})...
}

// A deliberately bounded attribute projection, not an OTLP record or
// registry-wide converter. Do not widen the shared CLI record dispatch.
#RPCRequestMetadataTemplateNames: {
	"rpc.connect_rpc.request.metadata"!: "rpc.request.metadata"
	"rpc.grpc.request.metadata"!:        "rpc.request.metadata"
}
#RPCRequestMetadataAttribute: {
	key!:    =~"^rpc[.](connect_rpc|grpc)[.]request[.]metadata[.][a-z0-9_-]+$"
	values!: [...string]
}
#RPCRequestMetadataRecord: {
	direction!: "forward"
	value!: {
		schema_url!: #SchemaURL
		attributes!: [#RPCRequestMetadataAttribute, ...#RPCRequestMetadataAttribute] & list.MaxItems(64)
	}
}
evolutionRPCRequestMetadataRecord?: #RPCRequestMetadataRecord
if _evolutionOperation.kind != "rpc_request_metadata_fan_in" {
	evolutionRPCRequestMetadataRecord?: _|_
}
if _evolutionOperation.kind == "rpc_request_metadata_fan_in" {
	evolutionRecordInput?: _|_
	evolutionRecord?:      _|_
	// Scope to the authentic two baseline definitions and the target plus
	// its two renamed aliases in head; no unrelated definitions or uses.
	let renames = evolutionMapping.rpc_request_metadata_fan_in
	_payloadMappingReady: true &
		(len(evolutionBaseline.metrics) == 0) &
		(len(evolutionHead.metrics) == 0) &
		(len(evolutionBaseline.spans) == 0) &
		(len(evolutionHead.spans) == 0) &
		(len(evolutionBaseline.events) == 0) &
		(len(evolutionHead.events) == 0) &
		(len(evolutionBaseline.entities) == 0) &
		(len(evolutionHead.entities) == 0) &
		(evolutionBaseline.attributes.local == evolutionBaseline.attributes.visible) &
		(evolutionHead.attributes.local == evolutionHead.attributes.visible) &
		(len(evolutionBaseline.attributes.local) == 2) &
		(len(evolutionHead.attributes.local) == 3) &
		([for old, target in renames {
			let before = evolutionBaseline.attributes.local[old]
			let retired = evolutionHead.attributes.local[old]
			let after = evolutionHead.attributes.local[target]
			{
				old_type: before.type == "template[string[]]"
				retired_alias: retired.type == before.type && retired.deprecated.reason == "renamed" &&
					retired.deprecated.renamed_to == target
				new_type: after.type == before.type
				active: !list.Contains([for name, _ in before {
					name...
				}], "deprecated") &&
					!list.Contains([for name, _ in after {
						name...
					}], "deprecated")
			}
		}] == [for _ in renames {{old_type: true, retired_alias: true, new_type: true, active: true}}])
	if evolutionRPCRequestMetadataRecord != _|_ && _evolutionReady {
		if evolutionRPCRequestMetadataRecord.value.schema_url != evolutionMapping.baseline {
			evolvedRPCRequestMetadata: error("RPC record schema does not match the selected rollout source")
		}
		let source = evolutionRPCRequestMetadataRecord.value.attributes
		let projected = [
			for row in source
			for old, target in renames
			if strings.HasPrefix(row.key, old+".") {
				key:    target + "." + strings.TrimPrefix(row.key, old+".")
				values: row.values
			},
		]
		let concreteRecord = json.Marshal(evolutionRPCRequestMetadataRecord)
		if len(concreteRecord) > 0 {
			evolvedRPCRequestMetadata: {
				schema_url: evolutionMapping.head...
				attributes: projected
			}
		}
		if len(projected) != len(source) || !list.UniqueItems([for row in projected {
			row.key...
		}]) {
			evolvedRPCRequestMetadata: error("RPC request metadata fan-in would collide; values are not merged")
		}
	}
}

// Authored SemConv 1.23.0 mapping is restricted to this metric. This is
// deliberately not a generic selector interpreter or a metric codec.
#JVMThreadDaemonMapping: {
	apply_to_metrics!: ["jvm.thread.count"]
	attribute_map!:    {"thread.daemon"!: "jvm.thread.daemon"}
}
#JVMThreadDaemonRecord: {
	direction!: "forward" | "reverse"
	value!: {
		schema_url!: #SchemaURL
		metric!:     "jvm.thread.count"
		count!:      #Int64 & >=0
		attributes!: {
			"thread.daemon"?:     bool
			"jvm.thread.daemon"?: bool
		}
	}
	if direction == "forward" {value: attributes: "jvm.thread.daemon"?: _|_}
	if direction == "reverse" {value: attributes: "thread.daemon"?: _|_}
}
evolutionJVMThreadRecord?: #JVMThreadDaemonRecord
if !_jvmThreadEvolution {evolutionJVMThreadRecord?: _|_}
if _jvmThreadEvolution {
	evolutionRecordInput?: _|_
	evolutionRecord?:      _|_
	let before = evolutionBaseline.metrics["jvm.thread.count"]
	let after = evolutionHead.metrics["jvm.thread.count"]
	let oldKey = "thread.daemon"
	let newKey = evolutionMapping.jvm_thread_daemon_rename.attribute_map[oldKey]
	let state = "jvm.thread.state"
	let members = ["new", "runnable", "blocked", "waiting", "timed_waiting", "terminated"]
	let old = evolutionBaseline.attributes.local
	let new = evolutionHead.attributes.local
	_payloadMappingReady: true &
		(before.instrument == "updowncounter") & (before.unit == "{thread}") &
		({for k, v in before if k != "attributes" {
			(k): v...
		}} ==
			{for k, v in after if k != "attributes" {
				(k): v...
			}}) &
		(len(evolutionBaseline.metrics) == 1) & (len(evolutionHead.metrics) == 1) &
		(len(evolutionBaseline.spans) == 0) & (len(evolutionHead.spans) == 0) &
		(len(evolutionBaseline.events) == 0) & (len(evolutionHead.events) == 0) &
		(len(evolutionBaseline.entities) == 0) & (len(evolutionHead.entities) == 0) &
		(len(old) == 1) & (len(new) == 2) &
		(old == evolutionBaseline.attributes.visible) & (new == evolutionHead.attributes.visible) &
		(old[oldKey].type == "boolean") & (old[oldKey] == new[newKey]) &
		([for member in new[state].type.members {{id: member.id, value: member.value}}] ==
			[for memberName in members {{id: memberName, value: memberName}}]) &
		([for k, _ in evolutionBaseline if k == "explicit_enum_values" {
			k...
		}] == []) &
		(evolutionHead.explicit_enum_values == {
			(state): {for id in members {
				(id): id...
			}}
		}) &
		({for key, binding in before.attributes {
			(key): {for k, v in binding if k != "requirement_level" {
				(k): v...
			}}
		}} == old) &
		({for key, binding in after.attributes {
			(key): {for k, v in binding if k != "requirement_level" {
				(k): v...
			}}
		}} == new) &
		(before.attributes[oldKey].requirement_level == "recommended") &
		(after.attributes[newKey].requirement_level == "recommended") &
		(after.attributes[state].requirement_level == "recommended")
	if evolutionJVMThreadRecord != _|_ && _evolutionReady {
		let record = evolutionJVMThreadRecord
		let input = record.value
		let routes = {
			forward: {
				source: oldKey
				target: newKey...
				to:     evolutionMapping.head...
			}, reverse: {
				source: newKey...
				target: oldKey
				to:     evolutionMapping.baseline...
			}
		}
		let route = routes[record.direction]
		let requiredSource = {
			forward: evolutionMapping.baseline...
			reverse: evolutionMapping.head...
		}
		if record.value.schema_url != requiredSource[record.direction] {
			evolvedJVMThreadRecord: error("JVM record schema does not match the selected evolution source")
		}
		if len(json.Marshal(record)) > 0 {
			evolvedJVMThreadRecord: {
				schema_url: route.to...
				metric:     input.metric...
				count:      input.count...
				attributes: {for k, v in input.attributes if k == route.source {
					(route.target): v...
				}}
			}
		}
	}
}

// Scoped first common addition operation: one new local opt-in string
// definition and exactly one attached histogram binding. No change to
// instrument, units, other bindings, declarations, or wire/data transports.
#MetricOptInBindingAddition: {
	metric!:     string & !=""
	attribute!:  string & !=""
	value_type!: "string"
}
#MetricOptInBindingRecord: {
	direction!: "forward" | "reverse"
	value!: {
		schema_url!: #SchemaURL
		metric!:     string & !=""
		payload!:    #HistogramPoint
	}
}
evolutionOptInBindingRecord?: #MetricOptInBindingRecord
if !_optInBindingEvolution {evolutionOptInBindingRecord?: _|_}
if _optInBindingEvolution {
	evolutionRecordInput?: _|_
	evolutionRecord?:      _|_
	let change = evolutionMapping.metric_opt_in_binding_addition
	let attr = change.attribute
	let before = evolutionBaseline.metrics[change.metric]
	let after = evolutionHead.metrics[change.metric]
	let beforeAttrs = [for name, _ in before.attributes {
		name...
	}]
	let added = after.attributes[attr]
	let declaration = evolutionHead.attributes.local[attr]
	_payloadMappingReady: true &
		(before.instrument == "histogram") &
		(before == {for k, v in after if k != "attributes" {
				(k): v...
			}
			attributes: {for k, v in after.attributes if k != attr {
				(k): v...
			}}
		}) &
		!list.Contains(beforeAttrs, attr) &
		(declaration.type == change.value_type) &
		!list.Contains([for field, _ in declaration {
			field...
		}], "deprecated") &
		(added.requirement_level == "opt_in") &
		({for k, v in added if k != "requirement_level" {
			(k): v...
		}} == declaration) &
		// Compare every catalog lane; even an unchanged dependency-owned
		// occurrence of the added key is out of scope.
		([for lane in ["local", "visible"] {
			let old = evolutionBaseline.attributes[lane]
			let head = evolutionHead.attributes[lane]
			!list.Contains([for name, _ in old {
				name...
			}], attr) &&
				head[attr] == declaration &&
				old == {for k, v in head if k != attr {
					(k): v...
				}}
		}] == [true, true])
	if evolutionOptInBindingRecord != _|_ && _evolutionReady {
		let record = evolutionOptInBindingRecord
		let routes = {
			forward: {
				from: evolutionMapping.baseline...
				to:   evolutionMapping.head...
			}
			reverse: {
				from: evolutionMapping.head...
				to:   evolutionMapping.baseline...
			}
		}
		let route = routes[record.direction]
		if record.value.schema_url != route.from || record.value.metric != change.metric {
			evolvedOptInBindingRecord: error("record schema or metric does not match the selected endpoint")
		}
		let keys = [for key, _ in record.value.payload.attributes {
			key...
		}]

		// Check presence, not truthiness, default, or equality to an
		// empty string. Never remove a label from an admitted record.
		if list.Contains(keys, attr) {
			evolvedOptInBindingRecord: error("added binding is present; its value is not representable in the source projection")
		}
		if len([for key in keys if !list.Contains(beforeAttrs, key) {
			key...
		}]) != 0 {
			evolvedOptInBindingRecord: error("record contains an attribute outside the admitted baseline projection")
		}
		if len(json.Marshal(record)) > 0 {
			evolvedOptInBindingRecord: {
				schema_url: route.to...
				metric:     record.value.metric...
				payload:    record.value.payload...
			}
		}
	}
}
