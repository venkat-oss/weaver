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
_batchReversible: "reversible" & evolutionPlan.mode
_batchRoute: {
	from: string
	to:   string
	names: {[string]: string}
	if evolutionBatch.direction == "forward" {
		from:  evolutionPlan.from
		to:    evolutionPlan.to
		names: evolutionPlan.forward
	}
	if evolutionBatch.direction == "reverse" {
		from:  evolutionPlan.to
		to:    evolutionPlan.from
		names: evolutionPlan.reverse
	}
}
_batchSourcePins: true & ([for row in evolutionBatch.records {row.value.schema_url}] ==
	[for _ in evolutionBatch.records {_batchRoute.from}])
evolvedMetricBatch: #EvolutionBatch & {
	if _batchDistinctIDs && _batchSourcePins && _batchReversible == "reversible" {
		contract_version: evolutionBatch.contract_version
		direction:        evolutionBatch.direction
		records: [
			for row in evolutionBatch.records {
				id: row.id
				value: {
					schema_url: _batchRoute.to
					metric:     _batchRoute.names[row.value.metric]
					payload:    row.value.payload
				}
			},
		]
	}
}
