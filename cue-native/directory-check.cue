// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

// Keep each file's original basename in errors and require exactly one typed
// document per file. Build a single declaration stream before resolving any
// references; merging the resolved maps would mask equivalent duplicates.
_directoryDefinitions: [string]: [{...}]
_directoryTypedDefinitions: _directoryDefinitions & {[string]: [#V2Source]}
_directoryFiles: list.SortStrings([for path, _ in _directoryDefinitions {path}])
source: {
	file_format: "definition/2"
	for field in ["attributes", "attribute_groups", "metrics", "spans", "events", "entities",
		"metric_refinements", "event_refinements", "span_refinements", "entity_refinements"] {
		(field): list.Concat([for path in _directoryFiles {_directoryTypedDefinitions[path][0][field]}])
	}
}

_directoryManifests?: [{
	file_format:  "definition_manifest/2.0"
	schema_url:   #SchemaURL
	description?: string
	stability?:   "stable" | "development"
	dependencies?: []
}]
if _directoryManifests != _|_ {
	publication: {
		for key, val in _directoryManifests[0]
		if key != "file_format" && key != "dependencies" {(key): val}
	}
}
