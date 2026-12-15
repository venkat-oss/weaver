@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

// Keep package-compatible framing apart from the semantic span body. The
// updater preserves the authored opening and closing marker lines.
otelSpanSnippets: {
	if !_otelMixedMode {
		for id, resolved in resolvedRegistry.spans {
			let attributes = [for key, _ in resolved.attributes {
				key
			}]
			let padding = {if len(attributes) == 0 {"\n\n"}, if len(attributes) > 0 {"\n"}}
			let snippetBody = (#OtelSpanBody & {
				span:                 resolved...
				renderRetiredSnippet: true
			}).text

			(id): (#OtelPackageSnippet & {body: snippetBody + padding}).text...
		}
	}
}
