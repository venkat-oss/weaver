// SPDX-License-Identifier: Apache-2.0

package registry

// Family-qualified keys prevent equal names on different signal kinds from
// colliding. All bodies are drawn from the same validated registry.
otelSignalSnippets: {
	// Presentation validation also applies when only snippets are exported.
	if len(_otelMetricOptionErrors) > 0 {
		authoring_error: error("OTel metric omitEnumTable requires documented enum bindings: \(_otelMetricOptionErrors)")
	}
	if len(registry.span_refinements) + len(registry.metric_refinements) + len(registry.event_refinements) + len(registry.entity_refinements) > 0 {
		authoring_error: error("mixed OTel snippets support local base signals only")
	}
	for id, body in otelSpanSnippets {("span:" + id): body}
	for id, body in otelEventSnippets {("event:" + id): body}
	for id, body in otelEntitySnippets {("entity:" + id): body}
	for id, metric in _otelDocumentedMetrics {
		let current = metric
		let row = #OtelMetricPageRow & {metric: current}
		("metric:" + id): (#OtelPackageSnippet & {body: row.section + "\n"}).text
	}
}
