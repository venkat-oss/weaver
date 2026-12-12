@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package view

import "strings"

#View: {
	source!:    "event-summary"
	stability!: "development" | "stable"
} | {
	source!:     "metric-inventory"
	instrument!: "counter" | "updowncounter" | "gauge" | "histogram"
	stability!:  "development" | "stable"
} | {
	source!:    "span-summary"
	kind!:      "internal" | "client" | "server" | "producer" | "consumer"
	stability!: "development" | "stable"
} | {
	source!:    "entity-identity-summary"
	stability!: "development" | "stable"
} | {
	source!:    "attribute-key-inventory"
	namespace!: string & =~"^[a-z][a-z0-9_]{0,31}$"
	stability!: "development" | "stable"
} | {
	source!:    "event-required-keys"
	stability!: "development" | "stable"
	namespace!: string & =~"^[a-z][a-z0-9_]{0,31}$"
} | {
	source!:    "span-sampling-keys"
	kind!:      "internal" | "client" | "server" | "producer" | "consumer"
	stability!: "development" | "stable"
} | {
	source!:        "metrics-requiring-attribute"
	attribute_key!: string & =~"^[a-z][a-z0-9_]*(\\.[a-z][a-z0-9_]*)*$" & strings.MaxRunes(256)
	stability!:     "development" | "stable"
}
#NamedViews: {
	[=~"^[a-z][a-z0-9-]{0,47}$"]: #View
}
views: #NamedViews
