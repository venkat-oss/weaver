// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

#MetricRename: {
	from: string & !=""
	to:   string & !="" & !=from
}

#RegistryEvolution: {
	mapping_version: "weaver.cue/evolution/1"
	baseline:        #SchemaURL
	head:            #SchemaURL & !=baseline
} & ({
	mode: "reversible" | "rollout_only"
	metric_renames: [#MetricRename, ...#MetricRename]
	histogram_coarsening?:   _|_
	integer_gauge_widening?: _|_
} | {
	mode:                    "rollout_only"
	metric_renames?:         _|_
	histogram_coarsening:    #HistogramCoarsening
	integer_gauge_widening?: _|_
} | {
	mode:                   "conditionally_reversible"
	metric_renames?:        _|_
	histogram_coarsening?:  _|_
	integer_gauge_widening: #IntegerGaugeWidening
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
// identity of the transformation. Span dispatch is reserved, not accepted.
#MetricEvolutionOperationKind: "metric_rename" | "histogram_coarsen" | "integer_gauge_widen"
#EvolutionOperationKind:       #MetricEvolutionOperationKind | "span_attribute_rename"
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
_evolutionOperation: #MetricEvolutionOperation & {
	mode: evolutionMapping.mode
	if evolutionMapping.metric_renames != _|_ {
		kind: "metric_rename"
	}
	if evolutionMapping.histogram_coarsening != _|_ {
		kind: "histogram_coarsen"
	}
	if evolutionMapping.integer_gauge_widening != _|_ {
		kind: "integer_gauge_widen"
	}
}

// Both snapshots must pass resolution separately. This admission model only
// covers local metric renames, explicit bucket coarsening and one gauge widening.
evolutionBaseline: #ResolvedRegistry
evolutionHead:     #ResolvedRegistry
evolutionMapping:  #RegistryEvolution
_evolutionBaselineDependencies: [] & evolutionBaseline.dependencies.direct
_evolutionHeadDependencies: [] & evolutionHead.dependencies.direct
_unsupportedEvolutionGroupInputs: [
	for side in [evolutionBaseline, evolutionHead]
	for k, val in side if k == "attribute_groups" || k == "metric_attribute_entries"
	for _, item in val {item},
]
_unsupportedEvolutionMetricRefinements: [
	for side in [evolutionBaseline, evolutionHead]
	for k, val in side.refinements if k == "metrics"
	for _, item in val {item},
]
_oldMetricNames: [for name, _ in evolutionBaseline.metrics {name}]
_newMetricNames: [for name, _ in evolutionHead.metrics {name}]
_mappingBaseline: (#ReleaseURL & {url: evolutionMapping.baseline})
_mappingHead: (#ReleaseURL & {url: evolutionMapping.head})
_evolutionLineage:   _mappingBaseline.family & _mappingHead.family
_evolutionIncreases: true & (
			_mappingHead.numbers[0] > _mappingBaseline.numbers[0] ||
	(_mappingHead.numbers[0] == _mappingBaseline.numbers[0] && _mappingHead.numbers[1] > _mappingBaseline.numbers[1]) ||
	(_mappingHead.numbers[0] == _mappingBaseline.numbers[0] && _mappingHead.numbers[1] == _mappingBaseline.numbers[1] && _mappingHead.numbers[2] > _mappingBaseline.numbers[2]))

_metricRenames: [
	for k, v in evolutionMapping if k == "metric_renames" for rename in v {rename},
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
			{for k, v in before if k != "name" {(k): v}} ==
			{for k, v in after if k != "name" {(k): v}})
		sameRequirementPresence: true & (
						evolutionBaseline.explicit_requirements.metrics[rename.from] ==
			evolutionHead.explicit_requirements.metrics[rename.to])
	},
]

// Consume each mapped endpoint exactly once. The remaining canonical metrics
// and their authored requirement presence must match, including their keys.
_unmappedEvolutionMetrics: {
	baseline: {for name, value in evolutionBaseline.metrics
		if !list.Contains([for rename in _metricRenames {rename.from}], name) {(name): value}}
	head: {for name, value in evolutionHead.metrics
		if !list.Contains([for rename in _metricRenames {rename.to}], name) {(name): value}}
}
_unmappedEvolutionRequirements: {
	baseline: {for name, value in evolutionBaseline.explicit_requirements.metrics
		if !list.Contains([for rename in _metricRenames {rename.from}], name) {(name): value}}
	head: {for name, value in evolutionHead.explicit_requirements.metrics
		if !list.Contains([for rename in _metricRenames {rename.to}], name) {(name): value}}
}

// The only renamed canonical fields are the metric keys and the release pin.
// Compare all other fields, including optional authored data, rather than
// maintaining a list of supported signal kinds that could become stale.
#UnmappedEvolutionFields: {
	snapshot: #ResolvedRegistry
	fields: {
		for k, v in snapshot if k != "metrics" && k != "explicit_requirements" && k != "publication" && k != "dependencies" {
			(k): v
		}
		publication: {for k, v in snapshot.publication if k != "schema_url" {(k): v}}
		explicit_requirements: {for k, v in snapshot.explicit_requirements if k != "metrics" {(k): v}}
		dependencies: {
			for key, value in snapshot.dependencies if key != "observed" {(key): value}

			// Observation of the root itself changes key with the release URL.
			root: snapshot.dependencies.observed[snapshot.publication.schema_url]
			observed: {for url, deps in snapshot.dependencies.observed if url != snapshot.publication.schema_url {(url): deps}}
		}
	}
}
_evolutionBaselineFields: (#UnmappedEvolutionFields & {snapshot: evolutionBaseline}).fields
_evolutionHeadFields: (#UnmappedEvolutionFields & {snapshot: evolutionHead}).fields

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
	list.UniqueItems([for change in _metricRenames {change.from}]) &
	list.UniqueItems([for change in _metricRenames {change.to}]) &
	(_unmappedEvolutionMetrics.baseline == _unmappedEvolutionMetrics.head) &
	(_unmappedEvolutionRequirements.baseline == _unmappedEvolutionRequirements.head) &
	(_evolutionBaselineFields == _evolutionHeadFields) &
	!list.Contains([for c in _metricRenameChecks {
		c.sourceExists && c.targetExists && !c.targetIsNew && !c.sourceRemoved &&
		c.sameDefinition && c.sameRequirementPresence
	}], false) & _payloadMappingReady

evolutionPlan: {
	mapping_version: string
	if _evolutionReady {
		// Reference the admission result from the exported value as well as vet.
		mapping_version: evolutionMapping.mapping_version
		mode:            _evolutionOperation.mode
		from:            evolutionMapping.baseline
		to:              evolutionMapping.head
		if _evolutionOperation.kind == "metric_rename" {
			mapped_metrics: len(_metricRenameChecks)
			forward: {for change in _metricRenames {(change.from): change.to}}
		}
		if _evolutionOperation.kind == "histogram_coarsen" {
			mapped_metrics:       1
			histogram_coarsening: evolutionMapping.histogram_coarsening
		}
		if _evolutionOperation.kind == "integer_gauge_widen" {
			mapped_metrics:         1
			integer_gauge_widening: evolutionMapping.integer_gauge_widening
			inverse_scope:          "only_values_in_int32_range"
			inverse_domain: {minimum: int32Minimum, maximum: int32Maximum}
			deployment_rollback_proven: false
		}
		if evolutionMapping.mode == "reversible" {
			reverse: {for change in _metricRenames {(change.to): change.from}}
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
evolutionRecord?: {
	direction: "forward" | "reverse"
	value:     #MetricEnvelope
}
if evolutionRecord != _|_ && _evolutionReady {
	_evolvingMetric: #MetricEnvelope & evolutionRecord.value
	if evolutionRecord.direction == "forward" {
		_evolvingMetric: schema_url: evolutionPlan.from
		if _evolutionOperation.kind == "metric_rename" {
			evolvedMetric: #MetricEnvelope & {
				schema_url: evolutionPlan.to
				metric:     evolutionPlan.forward[_evolvingMetric.metric]
				payload:    _evolvingMetric.payload
			}
		}
		if _evolutionOperation.kind == "histogram_coarsen" {
			_coarsening: evolutionMapping.histogram_coarsening
			_evolvingMetric: metric: _coarsening.metric
			evolvedMetric: {
				schema_url: evolutionPlan.to
				metric:     _coarsening.metric
				payload: (#CoarsenedHistogram & {
					mapping: _coarsening
					before:  _evolvingMetric.payload
				}).after
			}
		}
	}
	if evolutionRecord.direction == "reverse" && _evolutionOperation.kind == "metric_rename" && evolutionPlan.mode == "reversible" {
		_evolvingMetric: schema_url: evolutionPlan.to
		evolvedMetric: #MetricEnvelope & {
			schema_url: evolutionPlan.from
			metric:     evolutionPlan.reverse[_evolvingMetric.metric]
			payload:    _evolvingMetric.payload
		}
	}
	if _evolutionOperation.kind == "integer_gauge_widen" {
		let change = evolutionMapping.integer_gauge_widening
		_evolvingMetric: metric: change.metric
		if evolutionRecord.direction == "forward" {
			let point = _evolvingMetric.payload & #Int32GaugePoint
			evolvedMetric: #MetricEnvelope & {
				schema_url: evolutionPlan.to
				metric:     change.metric
				payload:    #Int64GaugePoint & point
			}
		}
		if evolutionRecord.direction == "reverse" {
			_evolvingMetric: schema_url: evolutionPlan.to
			let point = _evolvingMetric.payload & #Int64GaugePoint
			evolvedMetric: #MetricEnvelope & {
				schema_url: evolutionPlan.from
				metric:     change.metric
				payload:    #Int32GaugePoint & point
			}
		}
	}
}

if evolutionRecord != _|_ {
	if evolutionRecord.direction == "reverse" {
		_evolutionRollbackMode: ("reversible" | "conditionally_reversible") & evolutionMapping.mode
	}
}

// Fixture contract for non-empty delta points with explicit bounds and no
// exemplars. This is narrower than OTLP and does not claim runtime admission.
#HistogramBounds: [...number] & list.MaxItems(64)
#HistogramPoint: {
	temporality:     "delta"
	start_unix_nano: int & >=0
	time_unix_nano:  int & >start_unix_nano
	attributes: {[string]: string}
	bounds!: #HistogramBounds
	bucket_counts: [int & >=0, ...int & >=0] & list.MinItems(len(bounds)+1) & list.MaxItems(len(bounds)+1)
	count!: int & >0 & list.Sum(bucket_counts)
	sum:    number
	min:    number
	max:    number & >=min
}
#HistogramCoarsening: {
	metric:      string & !=""
	from_bounds: #HistogramBounds & list.MinItems(1)
	to_bounds:   #HistogramBounds & list.MaxItems(len(from_bounds)-1)
}

// The record and batch paths use the same loss-aware transform.
#CoarsenedHistogram: {
	mapping: #HistogramCoarsening
	before: #HistogramPoint & {bounds!: mapping.from_bounds}
	// End indices for each target interval, followed by the old +Inf
	// bucket. Each old bucket contributes exactly once.
	let ends = list.Concat([[for bound in mapping.to_bounds
		for i, original in mapping.from_bounds if original == bound {i}], [len(mapping.from_bounds)]])
	after: #HistogramPoint & {
		for k, v in before if k != "bounds" && k != "bucket_counts" {(k): v}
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
	attributes: {[string]: string}
	value: #Int64
}
#Int32GaugePoint: {
	#Int64GaugePoint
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
