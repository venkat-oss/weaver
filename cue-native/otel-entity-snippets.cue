@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import "strings"

// Package snippets share the canonical section used by entity pages, but
// the stock template trims the body and has its own marker framing.
otelEntitySnippets: {
	for id, entity in resolvedRegistry.entities {
		let inputEntity = entity
		let section = #OtelEntitySection & {
			input: inputEntity...
		}

		(id): (#OtelPackageSnippet & {body: strings.TrimSpace(section.body) + "\n\n"}).text...
	}
}
