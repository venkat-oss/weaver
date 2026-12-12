@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0
package registry

// Test-only; consumer invokes full native validation first. Source fields
// stay optional in #V2Source, unlike their canonical resolved defaults.
_pilotOnlyFile: [string & !=""] & _directoryFiles
let File = _pilotOnlyFile[0]
let Doc = _directoryTypedDefinitions[File][0]
checkRequirementWarningPilot: {
	file: File
	missing: [...(string & =~"^(metric|span|event|entity)[.].+")] & [
		for row in Doc.metrics if row.requirement_level == _|_ {"metric.\(row.name)"},
		for row in Doc.spans if row.requirement_level == _|_ {"span.\(row.type)"},
		for row in Doc.events if row.requirement_level == _|_ {"event.\(row.name)"},
		for row in Doc.entities if row.requirement_level == _|_ {"entity.\(row.type)"},
	]
}
