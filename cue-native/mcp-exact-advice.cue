@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"encoding/json"
	"list"
	"strings"
)

#McpAdviceSample: {
	attribute!: {
		name!:  #McpAdviceKey
		value!: string & strings.MaxRunes(_mcpAdviceLimits.value_max_runes)
	}
}
#McpAdviceRequest: {
	output!: "findings_only"
	samples!: [#McpAdviceSample, ...#McpAdviceSample] & list.MaxItems(_mcpAdviceLimits.max_batch)
}

_mcpAdviceRequest: #McpAdviceRequest
let sampleKeys = [for sample in _mcpAdviceRequest.samples {sample.attribute.name}]
mcpExactAdviceEvidence: [
	if _mcpAdviceReady && len(json.Marshal(_mcpAdviceRequest)) > 0
	for key in sampleKeys {
		name: key
		findings: (#McpAdviceForKey & {input: key}).findings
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
