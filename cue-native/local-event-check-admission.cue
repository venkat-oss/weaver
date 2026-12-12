@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0
package registry

import "encoding/json"

// Narrow stock-tested cohort. The canonical model still performs all
// resolution and validation after this additional authored shape fence.
#PilotStringAttribute: {
	key!:       string & !=""
	type!:      "string"
	stability!: "stable" | "development"
	brief!:     string & !=""
	examples!: [string, ...string]
}
#PilotEventBinding: {
	ref!:               string & !=""
	requirement_level!: "required" | "recommended" | "opt_in"
	examples?:          string
}
#PilotEvent: {
	name!:              string & !=""
	stability!:         "stable" | "development"
	brief!:             string & !=""
	note?:              string
	requirement_level?: "recommended" | "opt_in"
	attributes?: [...#PilotEventBinding]
}
#PilotEventDocument: {
	file_format!: "definition/2"
	attributes?: [...#PilotStringAttribute]
	events!: [#PilotEvent, ...#PilotEvent]
}
#PilotEventManifest: {
	file_format?: "definition_manifest/2.0"
	schema_url!:  #SchemaURL
	stability!:   "stable"
}

// Copy the concrete authored values before applying the narrower schema:
// unifying the source field itself with a closed definition would also
// prevent the standard importer from adding its unrelated list defaults.
_admittedEventDocs: [
	for _, docs in _directoryDefinitions {
		[#PilotEventDocument] & json.Unmarshal(json.Marshal(docs))
	},
]
_admittedEventManifest: [#PilotEventManifest] & json.Unmarshal(json.Marshal(_directoryManifests))
// A concrete receipt makes whole-input vet force validation of the complete
// narrow shape, including fields that do not affect the resolved model.
localEventCheckAdmission: true & (
				len(json.Marshal(_admittedEventDocs)) > 0 &&
	len(json.Marshal(_admittedEventManifest)) > 0)
