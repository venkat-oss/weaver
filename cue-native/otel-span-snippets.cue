// SPDX-License-Identifier: Apache-2.0

package registry

// Keep package-compatible framing apart from the semantic span body. The
// updater preserves the authored opening and closing marker lines.
otelSpanSnippets: {
	for id, resolvedBody in otelSpanBodies {
		let attributes = [for key, _ in resolvedRegistry.spans[id].attributes {key}]
		let padding = {if len(attributes) == 0 {"\n\n"}, if len(attributes) > 0 {"\n"}}
		(id): (#OtelPackageSnippet & {body: resolvedBody + padding}).text
	}
}
