@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

// A bounded structural check over assertions supplied by the caller. It
// cannot authenticate the inventory, verify a fence, or authorize a rollback.
#RollbackCohortOffset: #Int64 & >=0
#RollbackCohortScope: {
	baseline!:           #SchemaURL
	head!:               #SchemaURL
	metric!:             string & !=""
	cutover_id!:         string & !=""
	fence_epoch!:        string & !=""
	inventory_snapshot!: string & !=""
}
#RollbackPartitionWindow: {
	partition!:         string & !=""
	generation!:        string & !=""
	first_offset!:      #RollbackCohortOffset
	after_last_offset!: #RollbackCohortOffset & >=first_offset & <=(first_offset + 256)
}
#RollbackScannedGaugeRecord: {
	offset!: #RollbackCohortOffset
	value!:  #MetricEnvelope
}
#RollbackPartitionScan: {
	partition!:  string & !=""
	generation!: string & !=""
	records!:    [...#RollbackScannedGaugeRecord] & list.MaxItems(256)
}
rollbackInventory: close({
	scope!: #RollbackCohortScope
	// This is a declared assertion, not independent evidence from CUE.
	writer_fence!: "all_writers_fenced"
	partitions!:   [#RollbackPartitionWindow, ...#RollbackPartitionWindow] & list.MaxItems(32)
})
rollbackScans: close({
	scope!:      #RollbackCohortScope
	partitions!: [#RollbackPartitionScan, ...#RollbackPartitionScan] & list.MaxItems(32)
})

_inventoryPartitionIDs: list.SortStrings([for p in rollbackInventory.partitions {
	p.partition...
}])
_scannedPartitionIDs: list.SortStrings([for p in rollbackScans.partitions {
	p.partition...
}])
_expectedWindows: {for p in rollbackInventory.partitions {
	(p.partition): p...
}}
_scannedWindows: {for p in rollbackScans.partitions {
	(p.partition): p...
}}
_checkedWindows: [
	for id in _inventoryPartitionIDs {
		let expected = _expectedWindows[id]
		let actual = _scannedWindows[id]
		partition:         id
		generation:        expected.generation
		first_offset:      expected.first_offset
		after_last_offset: expected.after_last_offset
		count:             len(actual.records)
		let rowChecks = [
			for row in actual.records {
				let old = row.value.payload & #Int32GaugePoint
				metricOK:  row.value.metric == evolutionPlan.integer_gauge_widening.metric
				schemaOK:  row.value.schema_url == evolutionPlan.to
				payloadOK: old == row.value.payload
			},
		]
		valid: actual.generation == expected.generation &&
			len(actual.records) == expected.after_last_offset-expected.first_offset &&
			([for row in actual.records {
				row.offset...
			}] ==
				[for index, _ in actual.records {expected.first_offset + index}]) &&
			([for check in rowChecks {check.metricOK && check.schemaOK && check.payloadOK}] == [for _ in rowChecks {true}])
	},
]
_cohortOperation: #MetricEvolutionOperation & _evolutionOperation & {kind: "integer_gauge_widen"}
_cohortReady: _cohortOperation.kind == "integer_gauge_widen" &&
	evolutionPlan.deployment_rollback_proven == false &&
	rollbackInventory.writer_fence == "all_writers_fenced" &&
	rollbackInventory.scope == rollbackScans.scope &&
	rollbackInventory.scope.baseline == evolutionPlan.from &&
	rollbackInventory.scope.head == evolutionPlan.to &&
	rollbackInventory.scope.metric == evolutionPlan.integer_gauge_widening.metric &&
	list.UniqueItems(_inventoryPartitionIDs) &&
	list.UniqueItems(_scannedPartitionIDs) &&
	_inventoryPartitionIDs == _scannedPartitionIDs &&
	([for window in _checkedWindows {
		window.valid...
	}] == [for _ in _checkedWindows {true}])

rollbackCohortAssessment: close({
	contract_version:                "weaver.cue/rollback-cohort/1"
	external_evidence_authenticated: false
	deployment_rollback_proven:      false
	// Required to export a result; a failed check produces no partial artifact.
	checked_record_count: int & >=0
	if _cohortReady {
		disposition:           "inverse_domain_checked_for_declared_cohort"
		scope:                 rollbackInventory.scope
		asserted_writer_fence: rollbackInventory.writer_fence
		checked_record_count: list.Sum([for window in _checkedWindows {
			window.count...
		}])
		partitions: [
			for window in _checkedWindows {
				for k, v in window if k != "valid" {
					(k): v...
				}
			},
		]
	}
})
