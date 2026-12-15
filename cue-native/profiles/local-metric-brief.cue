@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"encoding/json"
	"list"
	"struct"
)

// Only the exact active brief rule from the pinned Packages asset is
// replaced. Select a closed authored model to match stock diagnostics.
#LocalBriefMetric: struct.MaxFields(6) & {
	name!:              =~"^[a-z][a-z0-9_.]*$"
	brief!:             string & !=""
	stability!:         "stable"
	instrument!:        "counter" | "gauge"
	unit!:              "1"
	requirement_level!: "recommended"
}
#LocalBriefDefinition: struct.MaxFields(2) & {
	file_format!: "definition/2"
	metrics!: [#LocalBriefMetric, ...#LocalBriefMetric] & list.MaxItems(4)
}
#LocalBriefManifest: struct.MaxFields(3) & {
	file_format!: "definition_manifest/2.0"
	schema_url!:  #SchemaURL
	stability!:   "stable"
}
_admittedLocalBrief: [for _, docs in _directoryDefinitions {[#LocalBriefDefinition] & json.Unmarshal(json.Marshal(docs))}] & [_]
_admittedLocalBriefManifest: [#LocalBriefManifest] & json.Unmarshal(json.Marshal(_directoryManifests))
// This closed profile always supplies one admitted publication. Bind it
// directly as well as through the general directory manifest projection, so
// whole vet does not discover publication presence through a late conditional.
publication: {
	schema_url: _admittedLocalBriefManifest[0].schema_url
	stability:  _admittedLocalBriefManifest[0].stability
}

packagePolicy: metric_brief_period: true
let Enabled = [for name, value in packagePolicy if json.Marshal(value) == "true" {name}] & ["metric_brief_period"]

// The legacy engine's finding iteration order is not a contract. For this
// first slice at most one finding is qualified, so no ordering is invented.
let Admitted = len(json.Marshal(_admittedLocalBrief)) > 0 &&
len(json.Marshal(_admittedLocalBriefManifest)) > 0 &&
len(Enabled) == 1 && len(packageFindings) <= 1
localMetricBriefAdmission: true & Admitted

// The host can only export the admitted result, not the unfenced canonical
// finding list. Both whole-input vet and direct output enforce the scope.
if Admitted {
	localMetricBriefFindings: packageFindings
}
