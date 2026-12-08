// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"list"
	"strings"
)

#MetricName: string & =~"^[a-z][a-z0-9]*(\\.[a-z][a-z0-9_]*)+$"
markdownMetricNames: [for metric in materialized.metrics {metric.name & #MetricName}]

_markdownGroups: {
	for metric in materialized.metrics {
		let name = metric.name & #MetricName
		let root = strings.Split(name, ".")[0]
		(root): (name): metric.brief
	}
}

// Match the v2_forge Markdown metric-namespace target without jq or MiniJinja.
metricMarkdown: {
	for root, metrics in _markdownGroups {
		let names = list.SortStrings([for name, _ in metrics {name}])
		(root): "# \(root) Metrics\n\n\n" + strings.Join([
			for name in names {"- `\(name)` - \(metrics[name])\n"},
		], "\n")
	}
}
