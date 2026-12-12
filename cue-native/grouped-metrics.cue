@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"list"
	"strings"
)

_groupedMetricOptions: close({stable_only: bool})
_visibleMetricKeys: list.SortStrings([
	for k, m in resolvedRegistry.metrics
	let excluded = len([for field, annotations in m if field == "annotations"
		for ns, settings in annotations if ns == "code_generation"
		for key, flag in settings if key == "exclude" && flag {true}]) > 0
	if !excluded && (!_groupedMetricOptions.stable_only || m.stability == "stable") {k},
])
_namespaces: list.SortStrings([for root, _ in {
	for name in _visibleMetricKeys {(strings.Split(name, ".")[0]): true}
} {root}])
metricGeneratorInput: {
	version: "weaver.generator.metric-namespaces/v1"
	namespaces: [for ns in _namespaces {
		root_namespace: ns
		metrics: [
			for id in _visibleMetricKeys if strings.Split(id, ".")[0] == ns {
				let m = resolvedRegistry.metrics[id]
				if m.provenance != _|_ {name: error("imported metrics are outside this generator scope")}
				name:       m.name
				brief:      m.brief
				instrument: m.instrument
				unit:       m.unit
			},
		]
	}]
}
