// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

#ServeCallerView: {
	source!:    "event-summary"
	stability!: "development" | "stable"
}

_serveCallerViews: [string]: #ServeCallerView

serveCallerViewResults: close({
	for name, spec in _serveCallerViews if spec.source == "event-summary" {
		(name): [
			for row in serveBrowseSnapshot.projections.event_summary
			if row.stability == spec.stability {row},
		] & list.MaxItems(50)
	}
})
