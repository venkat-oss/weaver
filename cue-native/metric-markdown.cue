@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"list"
	"strings"
)

// Mixed OTel pages use their own heading and name validation. Skip the
// unrelated compact projection in that lane, including during cue vet.
_enableCompactMetricMarkdown: *true | bool

#MetricName: string & =~"^[a-z][a-z0-9]*(\\.[a-z][a-z0-9_]*)+$"
markdownMetricNames: [for metric in materialized.metrics if _enableCompactMetricMarkdown {
	(metric.name & #MetricName)...
}]

// The marker lookup supplies the validated row before a page can render.
_markdownGroups: {
	for metric in materialized.metrics if _enableCompactMetricMarkdown {
		let name = metric.name
		let root = strings.Split(name, ".")[0]
		(root): {
			(name): metricSnippets["registry.metrics."+name]...
		}
	}
}

// Match the v2_forge Markdown metric-namespace target without jq or MiniJinja.
metricMarkdown: {
	for root, metrics in _markdownGroups {
		let names = list.SortStrings([for name, _ in metrics {
			name...
		}])
		(root): "# \(root) Metrics\n\n\n" + strings.Join([
			for name in names {
				metrics[name]...
			},
		], "\n")
	}
}

// Exact metric markers use the same row as the namespace page.
metricSnippets: {
	for metric in materialized.metrics if _enableCompactMetricMarkdown {
		let name = metric.name & #MetricName
		("registry.metrics." + name): "- `\(name)` - \(metric.brief)\n"
	}
}
