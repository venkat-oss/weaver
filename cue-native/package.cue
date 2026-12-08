// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"encoding/json"
	"encoding/yaml"
	"list"
)

// This slice uses a local, dependency-free registry. This deliberately accepts
// only an HTTP(S) versioned URL subset and a sibling resolved.yaml artifact.
publication: {
	schema_url:   string & =~"^https?://[^/?#[:space:]]+/([^/?#[:space:]]+/)*[0-9]+\\.[0-9]+\\.[0-9]+$"
	stability:    "stable" | "development"
	description?: string
}

_resolvedRegistryURI: *"resolved.yaml" | (string & !="")

_manifest: {
	file_format:           "manifest/2.0"
	schema_url:            publication.schema_url
	stability:             publication.stability
	resolved_registry_uri: _resolvedRegistryURI
	if publication.description != _|_ {
		description: publication.description
	}
}

#CatalogRow: {
	key:       string
	type:      string
	stability: string
	brief:     string
	note?:     string
	examples?: #ScalarExamples
}

_baseRows: {
	for k, v in registry.attributes {
		(k): #CatalogRow & {key: k, v}
	}
}
#SignalCatalogRows: {
	signals: {...}
	rows: {
		for id, signal in signals {
			(id): {
				for k, attr in signal.attributes {
					(k): #CatalogRow & {
						key: k
						for field, value in attr if field != "requirement_level" && field != "sampling_relevant" {
							(field): value
						}
					}
				}
			}
		}
	}

}

_useRows: (#SignalCatalogRows & {signals: output}).rows
_spanUseRows: (#SignalCatalogRows & {signals: spanOutput}).rows
_eventUseRows: (#SignalCatalogRows & {signals: eventOutput}).rows

// Index by complete attribute value: a use-site refinement can share the
// canonical key but require a separate catalog row.
_entries: {
	for _, a in _baseRows {(json.Marshal(a)): a}
	for groups in [_useRows, _spanUseRows, _eventUseRows] for _, rows in groups {
		for _, a in rows {(json.Marshal(a)): a}
	}
}
_catalogKeys: list.SortStrings([for k, _ in _entries {k}])
_index: {for i, k in _catalogKeys {(k): i}}
_baseKeys: list.SortStrings([for k, _ in _baseRows {k}])
_metricKeys: list.SortStrings([for k, _ in output {k}])
_resolvedMetrics: [
	for n in _metricKeys {
		let m = output[n]
		{
			name:       m.name
			instrument: m.instrument
			unit:       m.unit
			stability:  m.stability
			brief:      m.brief
			// A missing source requirement defaults at use time but is omitted on wire.
			for field, value in registry.metrics[n] if field == "requirement_level" {
				(field): value
			}
			let keys = list.SortStrings([for k, _ in m.attributes {k}])
			if len(keys) > 0 {
				attributes: [
					for k in keys {
						{
							base:              _index[json.Marshal(_useRows[n][k])]
							requirement_level: m.attributes[k].requirement_level
						}
					},
				]
			}
		}
	},
]

_spanKeys: list.SortStrings([for k, _ in spanOutput {k}])
_resolvedSpans: [
	for n in _spanKeys {
		let span = spanOutput[n]
		{
			for k, v in span if k != "attributes" && k != "requirement_level" {(k): v}
			for k, v in registry.spans[n] if k == "requirement_level" {(k): v}
			let keys = list.SortStrings([for k, _ in span.attributes {k}])
			if len(keys) > 0 {
				attributes: [
					for key in keys {
						{
							base: _index[json.Marshal(_spanUseRows[n][key])]
							for k, v in span.attributes[key] if k == "requirement_level" || k == "sampling_relevant" {(k): v}
						}
					},
				]
			}
		}
	},
]

_eventKeys: list.SortStrings([for k, _ in eventOutput {k}])
_resolvedEvents: [
	for n in _eventKeys {
		let event = eventOutput[n]
		{
			for k, v in event if k != "attributes" && k != "requirement_level" {(k): v}
			for k, v in registry.events[n] if k == "requirement_level" {(k): v}
			let keys = list.SortStrings([for k, _ in event.attributes {k}])
			if len(keys) > 0 {
				attributes: [
					for key in keys {
						{
							base:              _index[json.Marshal(_eventUseRows[n][key])]
							requirement_level: event.attributes[key].requirement_level
						}
					},
				]
			}
		}
	},
]

publicationArtifacts: {
	manifest: _manifest
	resolved: {
		file_format: "resolved/2.0"
		schema_url:  publication.schema_url
		attribute_catalog: [for k in _catalogKeys {_entries[k]}]
		registry: {
			attributes: [for k in _baseKeys {_index[json.Marshal(_baseRows[k])]}]
			attribute_groups: []
			spans:   _resolvedSpans
			metrics: _resolvedMetrics
			events:  _resolvedEvents
			entities: []
		}
		refinements: {
			spans: [for s in _resolvedSpans {s & {id: s.type}}]
			metrics: [for m in _resolvedMetrics {m & {id: m.name}}]
			events: [for e in _resolvedEvents {e & {id: e.name}}]
			entities: []
		}
	}
}

// CLI boundary: CUE serializes both artifacts from the same evaluation.
publicationWire: {
	manifest: yaml.Marshal(publicationArtifacts.manifest)
	resolved: yaml.Marshal(publicationArtifacts.resolved)
}
