// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

// Bounded batch of identified, arbitrary JSON metric payloads. Preserve
// occurrence IDs and stream order even when two records have identical data.
// The caller controls IDs; they do not attest to source or record delivery.
#EvolutionBatchRow: {
	id!:    string & !=""
	value!: #MetricEnvelope
}
#EvolutionBatch: {
	contract_version!: "weaver.cue/evolution-batch/1"
	direction!:        "forward" | "reverse"
	records!: [#EvolutionBatchRow, ...#EvolutionBatchRow] & list.MaxItems(64)
}
evolutionBatch: #EvolutionBatch
_batchDistinctIDs: true & list.UniqueItems([for row in evolutionBatch.records {row.id}])
_batchMode: ("reversible" | "conditionally_reversible" | "rollout_only") & evolutionPlan.mode
if _batchMode == "rollout_only" {
	evolutionBatch: direction: "forward"
	// Rollout-only renames are not a supported batch lane.
	_batchCoarsening: #HistogramCoarsening & evolutionPlan.histogram_coarsening
}
_batchRoute: {
	from: string
	to:   string
	names: {[string]: string}
	if evolutionBatch.direction == "forward" {
		from: evolutionPlan.from
		to:   evolutionPlan.to
		if _batchMode == "reversible" {names: evolutionPlan.forward}
		if _batchMode == "rollout_only" {
			names: (evolutionPlan.histogram_coarsening.metric): evolutionPlan.histogram_coarsening.metric
		}
		if _batchMode == "conditionally_reversible" {names: (evolutionPlan.integer_gauge_widening.metric): evolutionPlan.integer_gauge_widening.metric}
	}
	if evolutionBatch.direction == "reverse" {
		from: evolutionPlan.to
		to:   evolutionPlan.from
		if _batchMode == "reversible" {names: evolutionPlan.reverse}
		if _batchMode == "conditionally_reversible" {names: (evolutionPlan.integer_gauge_widening.metric): evolutionPlan.integer_gauge_widening.metric}
	}
}
_batchSourcePins: true & ([for row in evolutionBatch.records {row.value.schema_url}] ==
	[for _ in evolutionBatch.records {_batchRoute.from}])
// Int32 forward admission and int64 reverse admission are both constrained
// by the int32 wire representation at the old end. Group errors by record ID
// without using that map to order the output.
_batchGaugeDomain: {
	if _batchMode == "conditionally_reversible" {
		for row in evolutionBatch.records {
			(row.id): row.value.payload & #Int64GaugePoint & #Int32GaugePoint
		}
	}
}
_batchHistogramInputs: {
	if _batchMode == "rollout_only" {
		for row in evolutionBatch.records {
			(row.id): #HistogramPoint & row.value.payload & {bounds!: evolutionPlan.histogram_coarsening.from_bounds}
		}
	}
}
_batchHistogramDomain: {
	if _batchMode == "rollout_only" {
		for row in evolutionBatch.records {
			(row.id): (#CoarsenedHistogram & {
				mapping: evolutionPlan.histogram_coarsening
				before:  _batchHistogramInputs[row.id]
			}).after
		}
	}
}
evolvedMetricBatch: #EvolutionBatch & {
	if _batchDistinctIDs && _batchSourcePins {
		contract_version: evolutionBatch.contract_version
		direction:        evolutionBatch.direction
		records: [
			for row in evolutionBatch.records {
				id: row.id
				value: {
					schema_url: _batchRoute.to
					metric:     _batchRoute.names[row.value.metric]
					if _batchMode == "reversible" {payload: row.value.payload}
					if _batchMode == "conditionally_reversible" {payload: _batchGaugeDomain[row.id]}
					if _batchMode == "rollout_only" {payload: _batchHistogramDomain[row.id]}
				}
			},
		]
	}
}
