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
	metric_renames: [#MetricRename, ...#MetricRename]
} & ({
	mode: "reversible"
} | {
	mode: "rollout_only"
	rollout: {
		reason:     string & !=""
		checkpoint: string & !=""
	}
})

// Both snapshots must pass resolution separately. This admission model only
// covers intentional renames of local metrics with identical semantics.
evolutionBaseline: #ResolvedRegistry
evolutionMapping:  #RegistryEvolution
_evolutionBaselineDependencies: [] & evolutionBaseline.dependencies.direct
_evolutionHeadDependencies: [] & resolvedRegistry.dependencies.direct
_unsupportedEvolutionGroupInputs: [
	for side in [evolutionBaseline, resolvedRegistry]
	for k, val in side if k == "attribute_groups" || k == "metric_attribute_entries"
	for _, item in val {item},
]
_unsupportedEvolutionMetricRefinements: [
	for side in [evolutionBaseline, resolvedRegistry]
	for k, val in side.refinements if k == "metrics"
	for _, item in val {item},
]
_oldMetricNames: [for name, _ in evolutionBaseline.metrics {name}]
_newMetricNames: [for name, _ in resolvedRegistry.metrics {name}]
_mappingBaseline: (#ReleaseURL & {url: evolutionMapping.baseline})
_mappingHead: (#ReleaseURL & {url: evolutionMapping.head})
_evolutionLineage:   _mappingBaseline.family & _mappingHead.family
_evolutionIncreases: true & (
			_mappingHead.numbers[0] > _mappingBaseline.numbers[0] ||
	(_mappingHead.numbers[0] == _mappingBaseline.numbers[0] && _mappingHead.numbers[1] > _mappingBaseline.numbers[1]) ||
	(_mappingHead.numbers[0] == _mappingBaseline.numbers[0] && _mappingHead.numbers[1] == _mappingBaseline.numbers[1] && _mappingHead.numbers[2] > _mappingBaseline.numbers[2]))

_metricRenameChecks: [
	for rename in evolutionMapping.metric_renames {
		let before = evolutionBaseline.metrics[rename.from]
		let after = resolvedRegistry.metrics[rename.to]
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
			resolvedRegistry.explicit_requirements.metrics[rename.to])
	},
]

_evolutionReady: true &
	(evolutionMapping.baseline == evolutionBaseline.publication.schema_url) &
	(evolutionMapping.head == resolvedRegistry.publication.schema_url) &
	(_evolutionLineage != "") & _evolutionIncreases &
	(len(_evolutionBaselineDependencies) == 0) & (len(_evolutionHeadDependencies) == 0) &
	(len(_unsupportedEvolutionGroupInputs) == 0) &
	(len(_unsupportedEvolutionMetricRefinements) == 0) &
	list.UniqueItems([for change in evolutionMapping.metric_renames {change.from}]) &
	list.UniqueItems([for change in evolutionMapping.metric_renames {change.to}]) &
	(evolutionBaseline.entities == resolvedRegistry.entities) &
	(evolutionBaseline.attributes.local == resolvedRegistry.attributes.local) &
	!list.Contains([for c in _metricRenameChecks {
		c.sourceExists && c.targetExists && !c.targetIsNew && !c.sourceRemoved &&
		c.sameDefinition && c.sameRequirementPresence
	}], false)

evolutionPlan: {
	mapping_version: string
	if _evolutionReady {
		// Reference the admission result from the exported value as well as vet.
		mapping_version: evolutionMapping.mapping_version
		mode:            evolutionMapping.mode
		from:            evolutionMapping.baseline
		to:              evolutionMapping.head
		mapped_metrics:  len(_metricRenameChecks)
		forward: {for change in evolutionMapping.metric_renames {(change.from): change.to}}
		if evolutionMapping.mode == "reversible" {
			reverse: {for change in evolutionMapping.metric_renames {(change.to): change.from}}
		}
		if evolutionMapping.mode == "rollout_only" {
			rollout: evolutionMapping.rollout
		}
	}

}

// Project identity only. An opaque payload is carried unchanged; this is
// not an OTLP parser or a claim about arbitrary changes to metric data.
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
		evolvedMetric: #MetricEnvelope & {
			schema_url: evolutionPlan.to
			metric:     evolutionPlan.forward[_evolvingMetric.metric]
			payload:    _evolvingMetric.payload
		}
	}
	if evolutionRecord.direction == "reverse" && evolutionPlan.mode == "reversible" {
		_evolvingMetric: schema_url: evolutionPlan.to
		evolvedMetric: #MetricEnvelope & {
			schema_url: evolutionPlan.from
			metric:     evolutionPlan.reverse[_evolvingMetric.metric]
			payload:    _evolvingMetric.payload
		}
	}
}

if evolutionRecord != _|_ {
	if evolutionRecord.direction == "reverse" {
		_evolutionRollbackMode: "reversible" & evolutionMapping.mode
	}
}
