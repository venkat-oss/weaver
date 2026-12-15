@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

// Closed data projection for the locked Weaver Packages compact diagnostic
// template. It never reads a template or evaluates arbitrary Jinja or jq.
package diagnostics

import (
	"encoding/json"
	"list"
	"strings"
)

#Text: string & !~"[\u2028\u2029]"
#RequiredWarning: {
	group_id:    #Text
	path_or_url: #Text
}
#UnstableFormat: {
	file_format: "definition/2"
	provenance:  #Text
}
#Finding: {
	context:     {[string & =~"^[A-Za-z0-9_.-]+$"]: #Text}
	id:          #Text
	level:       "violation"
	message:     #Text
	signal_name: #Text | null
	signal_type: "entity" | "event" | "metric" | "span" | null
	type:        "PolicyFinding"
}
#DiagnosticRow: ({
	diagnostic: {ansi_message: string, message: #Text, severity: "Warning"}
	error: FailToResolveDefinition: {
		MissingRequirementLevelWarning: #RequiredWarning
	}
} | {
	diagnostic: {ansi_message: string, message: #Text, severity: "Warning"}
	error: FailToResolveDefinition: {
		UnstableFileFormat: #UnstableFormat
	}
} | {
	diagnostic: {ansi_message: string, message: #Text}
	error: {
		provenance: #Text
		type:       "policy_violation"
		violation:  #Finding
	}
})

diagnostics: [#DiagnosticRow, ...#DiagnosticRow] & list.MaxItems(64)

// Use named ordered structs; only context has dynamic keys. The stock
// renderer sorts keys, preserves array order, retains nulls, and strips
// precisely diagnostic.ansi_message. Keep all other admitted fields.
_rows: [
	for row in diagnostics {
		if row.error.FailToResolveDefinition.MissingRequirementLevelWarning != _|_ {
			let source = row.error.FailToResolveDefinition.MissingRequirementLevelWarning
			diagnostic: {
				message:  row.diagnostic.message...
				severity: row.diagnostic.severity...
			}
			error: FailToResolveDefinition: MissingRequirementLevelWarning: {
				group_id:    source.group_id
				path_or_url: source.path_or_url
			}
		}
		if row.error.FailToResolveDefinition.UnstableFileFormat != _|_ {
			let source = row.error.FailToResolveDefinition.UnstableFileFormat
			diagnostic: {
				message:  row.diagnostic.message...
				severity: row.diagnostic.severity...
			}
			error: FailToResolveDefinition: UnstableFileFormat: {
				file_format: source.file_format
				provenance:  source.provenance
			}
		}
		if row.error.violation != _|_ {
			let finding = row.error.violation
			diagnostic: {
				message: row.diagnostic.message...
			}
			error: {
				provenance: row.error.provenance
				type:       row.error.type
				violation: {
					context: {
						for key in list.SortStrings([for label, _ in finding.context {
							label...
						}]) {
							(key): finding.context[key]...
						}
					}
					id:          finding.id
					level:       finding.level
					message:     finding.message
					signal_name: finding.signal_name
					signal_type: finding.signal_type
					type:        finding.type
				}
			}
		}
	},
]

// MiniJinja tojson(false) HTML-safe escapes four literal characters. In
// encoded JSON text these characters can occur only within string tokens.
let Encoded = json.Marshal(_rows)
let Less = strings.Replace(Encoded, "<", "\\u003c", -1)
let Greater = strings.Replace(Less, ">", "\\u003e", -1)
let Amp = strings.Replace(Greater, "&", "\\u0026", -1)

// Validate the complete admitted input even on direct expression export.
if len(json.Marshal(diagnostics)) > 0 {
	packagesCompactDiagnosticText: strings.Replace(Amp, "'", "\\u0027", -1)
}
