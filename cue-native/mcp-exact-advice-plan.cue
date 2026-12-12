@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"encoding/json"
	"list"
	"strings"
)

_mcpAdviceLimits: {
	key_pattern:     "^[a-z][a-z0-9_]*(\\.[a-z][a-z0-9_]*)+$"
	key_max_runes:   128
	value_max_runes: 256
	max_batch:       64
}
#McpAdviceKey:      string & =~_mcpAdviceLimits.key_pattern & strings.MaxRunes(_mcpAdviceLimits.key_max_runes)
#McpCustomAdviceID: string & =~"^[a-z][a-z0-9_]+$" & strings.MaxRunes(64) & !="missing_attribute"

// Public policy is authored separately; only isolated concrete data is
// supplied under this host-owned field.
#McpAdvicePolicy: {
	exact!: [#McpAdviceKey]: {
		id:      #McpCustomAdviceID
		message: string & strings.MinRunes(1) & strings.MaxRunes(256)
	}
	denylist!: {
		id:     #McpCustomAdviceID
		prefix: string & strings.MinRunes(1) & strings.MaxRunes(64)
		suffix: string & strings.MinRunes(1) & strings.MaxRunes(128)
	}
}
#McpAdviceData: {
	attributes!: [...#McpAdviceKey] & list.MaxItems(64) & list.UniqueItems()
}
_mcpAdvicePolicy: #McpAdvicePolicy
_mcpAdviceData:   #McpAdviceData
let exactRules = _mcpAdvicePolicy.exact
let blocked = _mcpAdviceData.attributes

_mcpAdviceChecks: {
	// The proof only substitutes standalone string samples from a simple
	// dependency-free snapshot. Other advice-producing conditions are refused.
	noDependencies: resolvedRegistry.dependencies.closure & []
	registryKeys: [for key, _ in resolvedRegistry.attributes.local {key}] & list.MaxItems(4096)
	qualifiedDefinitions: [for _, attr in resolvedRegistry.attributes.local
		if attr.type != "string" || attr.stability != "stable" || attr.deprecated != _|_ {false}] & []
	boundedRules: [for key, _ in exactRules {key}] & [#McpAdviceKey, ...#McpAdviceKey] & list.MaxItems(64)
	disjoint: [for key, _ in exactRules if list.Contains(blocked, key) {key}] & []
	distinctIDs: [for _, rule in exactRules {rule.id}, _mcpAdvicePolicy.denylist.id] & list.UniqueItems()
}

// Force all typed fields at startup, including required declarations that
// would otherwise remain invisible when the corresponding decision set is empty.
_mcpAdviceReady: true & (
			len(json.Marshal(_mcpAdvicePolicy)) > 0 &&
	len(json.Marshal(_mcpAdviceData)) > 0 &&
	len(_mcpAdviceChecks.registryKeys) <= 4096 &&
	len(_mcpAdviceChecks.noDependencies)+len(_mcpAdviceChecks.qualifiedDefinitions)+len(_mcpAdviceChecks.disjoint) == 0 &&
	len(_mcpAdviceChecks.distinctIDs) == len(_mcpAdviceChecks.boundedRules)+1)
_mcpMissing: {
	id:     "missing_attribute"
	level:  "violation"
	prefix: "Attribute '"
	suffix: "' does not exist in the registry."
}
#McpTypedAdvice: {
	id:      string
	level:   "violation"
	message: string
	context: attribute_key: #McpAdviceKey
}
#McpAdviceForKey: {
	input: #McpAdviceKey
	let key = input
	findings: [...#McpTypedAdvice] & [
		if resolvedRegistry.attributes.local[key] == _|_ {
			id:      _mcpMissing.id
			level:   _mcpMissing.level
			message: "\(_mcpMissing.prefix)\(key)\(_mcpMissing.suffix)"
			context: attribute_key: key
		},
		if exactRules[key] != _|_ {
			id:      exactRules[key].id
			level:   "violation"
			message: exactRules[key].message
			context: attribute_key: key
		},
		if list.Contains(blocked, key) {
			id:      _mcpAdvicePolicy.denylist.id
			level:   "violation"
			message: "\(_mcpAdvicePolicy.denylist.prefix)\(key)\(_mcpAdvicePolicy.denylist.suffix)"
			context: attribute_key: key
		},
	]
}

// This finite startup table and its universal fallback are the sole
// policy authority for the future MCP transport. Requests don't invoke CUE.
mcpExactAdvicePlan: {
	ready:   _mcpAdviceReady
	limits:  _mcpAdviceLimits
	missing: _mcpMissing
	by_key: close({
		for key, _ in {
			for key in _mcpAdviceChecks.registryKeys if (key & #McpAdviceKey) != _|_ {(key): true}
			for key, _ in exactRules {(key): true}
			for key in blocked {(key): true}
		} {
			(key): {
				let selected = (#McpAdviceForKey & {input: key}).findings
				findings: [for finding in selected {{id: finding.id, level: finding.level, message: finding.message}}]
			}
		}
	})
}
