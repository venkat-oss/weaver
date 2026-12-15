@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"encoding/hex"
	"encoding/json"
	"encoding/yaml"
	"list"
	"math"
	"strings"
)

// Publication records the exact versioned URLs selected from local inputs.
publication: stability: #V2SignalStability

_resolvedRegistryURI: *"resolved.yaml" | (string & !="")

_dependencyIndices: {for i, url in resolvedRegistry.dependencies.closure {
	(url): i
}}
_distinctDependency: false & list.Contains(resolvedRegistry.dependencies.closure, resolvedRegistry.publication.schema_url)

_manifest: {
	file_format:           "manifest/2.0"
	schema_url:            resolvedRegistry.publication.schema_url
	stability:             resolvedRegistry.publication.stability
	resolved_registry_uri: _resolvedRegistryURI
	if len(resolvedRegistry.dependencies.direct) > 0 {
		dependencies: [for url in resolvedRegistry.dependencies.direct {{schema_url: url}}]
	}
	if resolvedRegistry.publication.description != _|_ {
		description: resolvedRegistry.publication.description
	}
}

#CatalogRow: {
	#ResolvedAttributeDefinition...
	key:         string
	provenance?: {source: int & >=0}
}

_baseRows: {
	for k, v in resolvedRegistry.attributes.local {
		// Extend the closed canonical row with its wire key before re-closing it.
		(k): (#CatalogRow & __reclose({
			key: k
			v...
		}))
	}
}
#BoundCatalogRow: {
	attributeKey: string
	bound:        {...}
	value: #CatalogRow & {
		key: attributeKey
		for field, val in bound if !list.Contains(["key", "requirement_level", "sampling_relevant", "provenance"], field) {
			(field): val...
		}
		for field, val in bound if field == "provenance" {
			provenance: {
				source: _dependencyIndices[val.source]...
			}
		}
	}
}
#SignalCatalogRows: {
	signals: {...}
	rows: {
		for id, signal in signals {
			(id): {
				for k, attr in signal.attributes {
					(k): (#BoundCatalogRow & {
						attributeKey: k
						bound:        attr...
					}).value
				}
			}
		}
	}
}

_groupUseRows: (#SignalCatalogRows & {signals: _publicAttributeGroups}).rows
_legacyHelperCatalogRows: (#SignalCatalogRows & {
	signals: {
		for k, groups in resolvedRegistry if k == "attribute_groups"
		for groupID, group in groups
		for field, _ in group.declaration if field == "retain_legacy_catalog" {
			(groupID): {
				attributes: group.attributes...
			}
		}
	}
}).rows
// Freeze the typed refinement projection before catalog key generation.
// Catalog iteration consumes concrete refinement rows without replaying computed overlays.
_publicationMetricRefinements: json.Unmarshal(json.Marshal({
	for kind, refinements in resolvedRegistry.refinements if kind == "metrics" {
		refinements...
	}
}))
_metricRefinementSignals: {
	for id, ref in _publicationMetricRefinements {
		(id): ref.resolved...
	}
}
_metricRefinementUseRows: (#SignalCatalogRows & {signals: _metricRefinementSignals}).rows
_useRows:                 (#SignalCatalogRows & {signals: resolvedRegistry.metrics}).rows
// Concrete span rows and refinements are reused by catalog expansion and
// by wire signals; do not replay the evaluator's group overlays per index.
_publicationSpans:           json.Unmarshal(json.Marshal(resolvedRegistry.spans))
_spanUseRows:                (#SignalCatalogRows & {signals: _publicationSpans}).rows
_publicationSpanRefinements: json.Unmarshal(json.Marshal(resolvedRegistry.refinements.spans))
_spanRefinementSignals: {for id, ref in _publicationSpanRefinements {
	(id): ref.resolved...
}}
_spanRefinementUseRows:       (#SignalCatalogRows & {signals: _spanRefinementSignals}).rows
_eventUseRows:                (#SignalCatalogRows & {signals: resolvedRegistry.events}).rows
_publicationEventRefinements: json.Unmarshal(json.Marshal(resolvedRegistry.refinements.events))
_eventRefinementSignals: {for id, ref in _publicationEventRefinements {
	(id): ref.resolved...
}}
_eventRefinementUseRows: (#SignalCatalogRows & {signals: _eventRefinementSignals}).rows
_entityDescriptionInputs: {
	for id, entity in resolvedRegistry.entities {
		(id): {
			attributes: entity.description...
		}
	}
}
_entityUseRows: (#SignalCatalogRows & {signals: _entityDescriptionInputs}).rows

_publicationEntityRefinements: json.Unmarshal(json.Marshal({
	for kind, refs in resolvedRegistry.refinements if kind == "entities" {
		refs...
	}
}))
_entityRefinementDescriptionInputs: {
	for id, ref in _publicationEntityRefinements {
		(id): {
			attributes: ref.resolved.description...
		}
	}
}
_entityRefinementUseRows: (#SignalCatalogRows & {signals: _entityRefinementDescriptionInputs}).rows
_entityRefinementIdentityRows: [
	for _, ref in _publicationEntityRefinements for component in ref.resolved.identity {
		(#BoundCatalogRow & {
			attributeKey: component.key
			bound:        component...
		}).value
	},
]

_spanLinkCatalogRows: [
	for spanSet in [_publicationSpans, _spanRefinementSignals] for _, span in spanSet
	for field, links in span if field == "links" for link in links for attr in link.attributes {
		(#BoundCatalogRow & {
			attributeKey: attr.key
			bound:        attr...
		}).value
	},
]

// Catalog identity is independent of the CUE declaration order, including
// when the same row reaches the catalog through a use-site projection.
#CatalogKey: {
	row: #CatalogRow
	// Freeze the sort-only value so field lookups do not replay use-site overlays.
	let concrete = json.Unmarshal(json.Marshal(row))
	_notes: [for field, value in concrete if field == "note" {
		value...
	}]
	// Match stock's Option ordering when equal catalog rows differ by note.
	// The presence tag is sort-only; it does not alter the published row.
	_stringType: (concrete.type & "string") != _|_
	_sortRow: {
		for field, value in concrete if field != "note" && (!_stringType || field != "examples") {
			(field): value...
		}
		note: [len(_notes), _notes]
		if _stringType {
			let authoredExamples = [for field, value in concrete if field == "examples" {
				value...
			}]
			if len(authoredExamples) == 0 {
				examples: [0]
			}
			for value in authoredExamples {
				// Hex preserves UTF-8 order without JSON string escaping.
				// Scalar string examples precede arrays in stock's Examples enum.
				if (value & string) != _|_ {
					examples: [1, hex.Encode(value)]
				}
				if (value & string) == _|_ {
					// '/' sorts before hex digits but after the closing
					// JSON quote, so shorter elements and shorter arrays
					// sort first when the other value shares their prefix.
					examples: [2, strings.Join([for item in value {"\(hex.Encode(item))/"}], "")]
				}
			}
		}
	}
	_fields: list.SortStrings([for field, _ in _sortRow {
		field
	}])
	key: json.Marshal([
		concrete.key,
		for field in _fields if field == "deprecated" || field == "provenance" {
			let item = concrete[field]
			[field, [
				for nested in list.SortStrings([for name, _ in item {
					name
				}]) {
					[nested, item[nested]]
				},
			]]
		},
		for field in _fields if field != "deprecated" && field != "provenance" {
			[field, _sortRow[field]]
		},
	])
}

// Index by complete attribute value: a use-site refinement can share the
// canonical key but require a separate catalog row.
_entries: {
	for _, a in _baseRows {
		((#CatalogKey & {
			row: a...
		}).key): a
	}
	for a in _spanLinkCatalogRows {
		((#CatalogKey & {
			row: a...
		}).key): a
	}
	for a in _entityRefinementIdentityRows {
		((#CatalogKey & {
			row: a...
		}).key): a
	}
	for groups in [_useRows, _spanUseRows, _spanRefinementUseRows, _eventUseRows, _eventRefinementUseRows, _entityUseRows, _entityRefinementUseRows, _groupUseRows, _legacyHelperCatalogRows, _metricRefinementUseRows] for _, rows in groups {
		for _, a in rows {
			((#CatalogKey & {
				row: a...
			}).key): a
		}
	}
}
_catalogKeys: list.SortStrings([for k, _ in _entries {
	k
}])
_index: {for i, k in _catalogKeys {
	(k): i...
}}
_baseKeys: list.SortStrings([for k, _ in _baseRows {
	k
}])
_metricKeys: list.SortStrings([for k, _ in resolvedRegistry.metrics {
	k
}])
// Materialization carries schema URLs; protobuf/YAML catalogs index their
// own dependency list. Translate here, not when matching an entity name.
#WireAssociation: {
	input: {...}
	value: {
		for k, v in input if k == "type" {
			type: v...
		}
		for k, v in input if k == "provenance" {
			provenance: {
				source: _dependencyIndices[v.source]...
			}
		}
		for k, v in input if k == "one_of" || k == "all_of" {
			(k): [for child in v {
				(#WireAssociation & {
					input: child...
				}).value...
			}]
		}
	}
}
_resolvedMetrics: [
	for n in _metricKeys {
		let m = resolvedRegistry.metrics[n]
		{

			// Optional declarations retain the existing wire key order without emitting absent fields.
			annotations?: _
			attributes?:  _
			deprecated?:  _
			name:         m.name

			instrument:         m.instrument
			note?:              string
			requirement_level?: #SignalRequirement

			unit: m.unit

			stability: m.stability

			brief: m.brief
			for k, v in m if k == "deprecated" || k == "annotations" || k == "note" {

				(k): v...
			}

			// A missing source requirement defaults at use time but is omitted on wire.
			for field, value in resolvedRegistry.explicit_requirements.metrics[n] if field == "requirement_level" {

				(field): value
			}
			for k, value in m if k == "provenance" {
				provenance: {

					source: _dependencyIndices[value.source]...
				}
			}
			for k, refs in m if k == "entity_associations" && len(refs) > 0 {
				entity_associations: [for ref in refs {
					(#WireAssociation & {

						input: ref...
					}).value...
				}]
			}
			let keys = list.SortStrings([for k, _ in m.attributes {
				k
			}])
			if len(keys) > 0 {
				attributes: [
					for k in keys {
						{
							base: _index[(#CatalogKey & {

									row: _useRows[n][k]...
								}).key]
							requirement_level: m.attributes[k].requirement_level
						}
					},
				]
			}
		}
	},
]

_metricRefinementWire: {
	for item in _resolvedMetrics {

		(item.name): (item & {

			id: item.name
		})...
	}
	for refinementID, ref in _publicationMetricRefinements {
		let metric = ref.resolved
		(refinementID): {

			// Keep refinement projection order independent of comprehension scheduling.
			annotations?:       _
			attributes?:        _
			brief?:             string
			deprecated?:        _
			id:                 refinementID
			instrument?:        string
			name?:              string
			note?:              string
			requirement_level?: #SignalRequirement
			stability?:         string
			unit?:              string
			for field, val in metric if !list.Contains(["attributes", "entity_associations", "provenance", "requirement_level"], field) {

				(field): val
			}
			for field, val in ref.explicit_requirement {

				(field): val
			}
			for field, refs in metric if field == "entity_associations" && len(refs) > 0 {
				entity_associations: [for association in refs {
					(#WireAssociation & {

						input: association...
					}).value...
				}]
			}
			let keys = list.SortStrings([for key, _ in metric.attributes {
				key
			}])
			if len(keys) > 0 {
				attributes: [
					for key in keys {
						base: _index[(#CatalogKey & {

								row: _metricRefinementUseRows[refinementID][key]...
							}).key]
						requirement_level: metric.attributes[key].requirement_level
					},
				]
			}
		}
	}
}

#SpanWireProjection: {
	input:       #ResolvedSpan
	requirement: {requirement_level?: #SignalRequirement}
	rows:        {...}
	owner?:      #SchemaURL
	ordering: *list.SortStrings([for key, _ in input.attributes {
		key
	}]) | ([...string] & list.UniqueItems())
	let sorted = list.SortStrings([for key, _ in input.attributes {
		key
	}])
	if ordering != _|_ {
		if list.SortStrings(ordering) != sorted {error("span wire order differs from canonical bindings")}
	}
	value: {
		for k, v in input if !list.Contains(["attributes", "links", "requirement_level", "entity_associations"], k) {
			(k): v...
		}
		if owner != _|_ {
			provenance: {
				source: _dependencyIndices[owner]...
			}
		}
		for k, v in requirement if k == "requirement_level" {
			(k): v...
		}
		for k, refs in input if k == "entity_associations" && len(refs) > 0 {
			(k): [for association in refs {
				(#WireAssociation & {
					input: association...
				}).value...
			}]
		}
		for field, boundLinks in input if field == "links" {
			links: [
				for link in boundLinks {
					for k, v in link if k != "attributes" {
						(k): v...
					}
					if len(link.attributes) > 0 {
						attributes: [
							for attr in link.attributes {
								let boundRow = (#BoundCatalogRow & {
									attributeKey: attr.key
									bound:        attr...
								}).value
								base: _index[(#CatalogKey & {
										row: boundRow...
									}).key]
								requirement_level: attr.requirement_level
							},
						]
					}
				},
			]
		}
		let keys = ordering
		if len(keys) > 0 {
			attributes: [
				for key in keys {
					base: _index[(#CatalogKey & {
							row: rows[key]...
						}).key]...
					for k, v in input.attributes[key] if k == "requirement_level" || k == "sampling_relevant" {
						(k): v...
					}
				},
			]
		}
	}
}
_spanKeys: list.SortStrings([for k, _ in _publicationSpans {
	k
}])
_resolvedSpans: [
	for n in _spanKeys {
		(#SpanWireProjection & {
			input:       _publicationSpans[n]...
			requirement: resolvedRegistry.explicit_requirements.spans[n]...
			rows:        _spanUseRows[n]...
			if resolvedRegistry.dependency_symbols.spans[n] != _|_ {
				owner:    resolvedRegistry.dependency_symbols.spans[n].selected_owner
				ordering: resolvedRegistry.span_binding_order[n]
			}
		}).value...
	},
]

_spanRefinementWire: {
	for span in _resolvedSpans {
		(span.type): (span & {
			id: span.type...
		})...
	}
	for refinementID, refinement in _publicationSpanRefinements {
		(refinementID): {
			id: refinementID
			(#SpanWireProjection & {
				input: refinement.resolved...
				requirement: {
					if !(#IsNestedLegacySpan & {
						declaration: refinement.declaration...
					}).value {
						resolvedRegistry.explicit_requirements.spans[refinement.parent]...
					}
				}
				rows: _spanRefinementUseRows[refinementID]...
			}).value...
		}
	}
}

#EventWireProjection: {
	input:       #ResolvedEvent
	requirement: {requirement_level?: #SignalRequirement}
	rows:        {...}
	value: {
		for k, v in input if !list.Contains(["attributes", "requirement_level", "entity_associations", "provenance"], k) {
			(k): v...
		}
		for k, origin in input if k == "provenance" {
			provenance: {
				source: _dependencyIndices[origin.source]...
			}
		}
		for k, v in requirement if k == "requirement_level" {
			(k): v...
		}
		for k, refs in input if k == "entity_associations" && len(refs) > 0 {
			(k): [for association in refs {
				(#WireAssociation & {
					input: association...
				}).value...
			}]
		}
		let keys = list.SortStrings([for k, _ in input.attributes {
			k
		}])
		if len(keys) > 0 {
			attributes: [
				for key in keys {
					base: _index[(#CatalogKey & {
							row: rows[key]...
						}).key]
					requirement_level: input.attributes[key].requirement_level
				},
			]
		}
	}
}
_eventKeys: list.SortStrings([for k, _ in resolvedRegistry.events {
	k
}])
_resolvedEvents: [
	for name in _eventKeys {
		(#EventWireProjection & {
			input:       resolvedRegistry.events[name]...
			requirement: resolvedRegistry.explicit_requirements.events[name]...
			rows:        _eventUseRows[name]...
		}).value...
	},
]
_eventRefinementWire: {
	for e in _resolvedEvents {
		(e.name): (e & {
			id: e.name...
		})...
	}
	for refinementID, ref in _publicationEventRefinements {
		(refinementID): {
			id: refinementID
			(#EventWireProjection & {
				input:       ref.resolved...
				requirement: resolvedRegistry.explicit_requirements.events[ref.parent]...
				rows:        _eventRefinementUseRows[refinementID]...
			}).value...
		}
	}
}
#EntityWireProjection: {
	input:       #ResolvedEntity
	requirement: {requirement_level?: #SignalRequirement}
	rows:        {...}
	value: {
		for k, v in input if !list.Contains(["identity", "description", "requirement_level"], k) {
			(k): v...
		}
		for k, v in requirement if k == "requirement_level" {
			(k): v...
		}
		identity: [
			for component in input.identity {
				let boundRow = (#BoundCatalogRow & {
					attributeKey: component.key
					bound:        component...
				}).value

				_index[(#CatalogKey & {
						row: boundRow...
					}).key]...
			},
		]
		let keys = list.SortStrings([for k, _ in input.description {
			k
		}])
		if len(keys) > 0 {
			description: [
				for key in keys {
					base: _index[(#CatalogKey & {
							row: rows[key]...
						}).key]
					requirement_level: input.description[key].requirement_level
				},
			]
		}
	}
}
_entityKeys: list.SortStrings([for k, _ in resolvedRegistry.entities {
	k
}])
_resolvedEntities: [
	for n in _entityKeys {
		(#EntityWireProjection & {
			input:       resolvedRegistry.entities[n]...
			requirement: resolvedRegistry.explicit_requirements.entities[n]...
			rows:        _entityUseRows[n]...
		}).value...
	},
]
_entityRefinementWire: {
	for entity in _resolvedEntities {
		(entity.type): (entity & {
			id: entity.type...
		})...
	}
	for refinementID, refinement in _publicationEntityRefinements {
		(refinementID): {
			id: refinementID
			(#EntityWireProjection & {
				input:       refinement.resolved...
				requirement: resolvedRegistry.explicit_requirements.entities[refinement.parent]...
				rows:        _entityRefinementUseRows[refinementID]...
			}).value...
		}
	}
}

// Only emit an adjacency when known from supplied package facts. A direct
// attribute projection does not claim the provider's graph is known here.
dependencyGraph: resolvedRegistry.dependencies.observed

// Metrics may carry JSON integers and decimals on stock package wire.
// Keep authored values, rejecting decimals outside the conservative stock
// round-trip scope instead of rounding them or publishing unreadable bytes.
#WireMetricConfigInteger: int & >=-9223372036854775808 & <=18446744073709551615

// Exact bounded decimal lattice: six fractional and up to eight whole digits.
#WireMetricConfigDecimal: float & >=-100000000 & <=100000000 & math.MultipleOf(0.000001)
#WireMetricConfig: null | bool | #WireMetricConfigInteger | #WireMetricConfigDecimal | string |
	[...#WireMetricConfig] | {[string]: #WireMetricConfig}
#StockMetricConfigWire: {
	annotations?: {
		config?: #WireMetricConfig
		...
	}
	...
}

publicationArtifacts: {
	manifest: _manifest
	resolved: {
		file_format: "resolved/2.0"
		schema_url:  resolvedRegistry.publication.schema_url
		if len(resolvedRegistry.dependencies.closure) > 0 {dependencies: resolvedRegistry.dependencies.closure}

		// Preserve the catalog row closure through the list projection.
		attribute_catalog: [for k in _catalogKeys {
			close({key?: string, _entries[k]...})
		}]
		registry: {
			attributes: [for k in _baseKeys {
				_index[(#CatalogKey & {
						row: _baseRows[k]...
					}).key]...
			}]
			attribute_groups: [
				for groupID in _publicAttributeGroupIDs
				let group = _publicAttributeGroups[groupID] {
					for field, val in group if field != "attributes" && field != "provenance" {
						(field): val...
					}
					for field, val in group if field == "provenance" {
						provenance: {
							source: _dependencyIndices[val.source]...
						}
					}
					attributes: [
						for key in _publicAttributeGroupMemberOrder[groupID] {
							base: _index[(#CatalogKey & {
									row: _groupUseRows[groupID][key]...
								}).key]
							requirement_level: group.attributes[key].requirement_level
						},
					]
				},
			]
			spans: _resolvedSpans
			metrics: [for metric in _resolvedMetrics {
				(metric & #StockMetricConfigWire)...
			}]
			events:   _resolvedEvents
			entities: _resolvedEntities
		}
		refinements: {
			spans: [for id in list.SortStrings([for id, _ in _spanRefinementWire {
				id
			}]) {
				_spanRefinementWire[id]...
			}]
			metrics: [for id in list.SortStrings([for id, _ in _metricRefinementWire {
				id
			}]) {
				(_metricRefinementWire[id] & #StockMetricConfigWire)...
			}]
			events: [for id in list.SortStrings([for id, _ in _eventRefinementWire {
				id
			}]) {
				_eventRefinementWire[id]...
			}]
			entities: [for id in list.SortStrings([for id, _ in _entityRefinementWire {
				id
			}]) {
				_entityRefinementWire[id]...
			}]
		}
	}
}

// CLI boundary: CUE serializes both artifacts from the same evaluation.
publicationWire: {
	manifest: yaml.Marshal(publicationArtifacts.manifest)
	resolved: yaml.Marshal(publicationArtifacts.resolved)
}
