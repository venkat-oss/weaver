// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"encoding/json"
	"list"
	"strings"
)

#McpAdviceKey:      string & =~"^[a-z][a-z0-9_]*(\\.[a-z][a-z0-9_]*)+$" & strings.MaxRunes(128)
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
#McpAdviceSample: {
	attribute!: {
		name!:  #McpAdviceKey
		value!: string & strings.MaxRunes(256)
	}
}
#McpAdviceRequest: {
	output!: "findings_only"
	samples!: [#McpAdviceSample, ...#McpAdviceSample] & list.MaxItems(64)
}

_mcpAdvicePolicy:  #McpAdvicePolicy
_mcpAdviceData:    #McpAdviceData
_mcpAdviceRequest: #McpAdviceRequest

let exactRules = _mcpAdvicePolicy.exact
let blocked = _mcpAdviceData.attributes
let sampleKeys = [for sample in _mcpAdviceRequest.samples {sample.attribute.name}]

_mcpAdviceChecks: {
	requiredRequest: len(json.Marshal(_mcpAdviceRequest)) > 0
	// The proof only substitutes standalone string samples from a simple
	// dependency-free snapshot. Other advice-producing conditions are refused.
	noDependencies: resolvedRegistry.dependencies.direct & []
	qualifiedDefinitions: [for _, attr in resolvedRegistry.attributes.local
		if attr.type != "string" || attr.stability != "stable" || attr.deprecated != _|_ {false}] & []
	boundedRules: [for key, _ in exactRules {key}] & [#McpAdviceKey, ...#McpAdviceKey] & list.MaxItems(64)
	disjoint: [for key, _ in exactRules if list.Contains(blocked, key) {key}] & []
	distinctIDs: [for _, rule in exactRules {rule.id}, _mcpAdvicePolicy.denylist.id] & list.UniqueItems()
}
#McpTypedAdvice: {
	id:      string
	level:   "violation"
	message: string
	context: attribute_key: #McpAdviceKey
}
mcpExactAdviceEvidence: [
	if _mcpAdviceChecks.requiredRequest
	if len(_mcpAdviceChecks.boundedRules) > 0
	// Mention all checks here, so a selective export still refuses.
	if len(_mcpAdviceChecks.noDependencies)+len(_mcpAdviceChecks.qualifiedDefinitions)+len(_mcpAdviceChecks.disjoint) == 0
	if len(_mcpAdviceChecks.distinctIDs) == len(_mcpAdviceChecks.boundedRules)+1
	for key in sampleKeys {
		name: key
		findings: [...#McpTypedAdvice] & [
			if resolvedRegistry.attributes.local[key] == _|_ {
				id:      "missing_attribute"
				level:   "violation"
				message: "Attribute '\(key)' does not exist in the registry."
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
	},
]
mcpExactAdviceReport: {
	total_samples_checked: len(sampleKeys)
	findings: [
		for row in mcpExactAdviceEvidence if len(row.findings) > 0 {
			name: row.name
			findings: [for finding in row.findings {
				id:      finding.id
				level:   finding.level
				message: finding.message
			}]
		},
	]
	samples_with_findings: len(findings)
}
