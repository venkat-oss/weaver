@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import (
	hash "crypto/sha256"
	"encoding/hex"
	"encoding/yaml"
)

let fromVersion = "https://opentelemetry.io/schemas/1.36.0"
let toVersion = "https://opentelemetry.io/schemas/1.37.0"
let oldKey = "enduser.role"
let newKey = "user.roles"

#RolePinnedYAML: {
	raw: string
	pin: string
	verified: {
		let input = raw
		let actual = hex.Encode(hash.Sum256(input))
		sha256: actual & pin
		if actual == pin {document: yaml.Unmarshal(input)}
	}
}

// Original, unmodified bytes from the pinned SemConv v1.40.0 ref.
// The schema files evidence the historical mapping. The current authored
// definitions evidence the old deprecated scalar and the new array type,
// not a claim to have retrieved an entire historical registry.
roleEvolutionMapping: close({
	mapping_version!: "weaver.cue/enduser-role-evolution/1"
	sources!:         #RoleEvolutionSources
})
let Sources = roleEvolutionMapping.sources

#RoleEvolutionSources: {
	prior_schema:     string
	rollout_schema:   string
	deprecated_model: string
	head_model:       string
}

let oldSchema = (#RolePinnedYAML & {
	raw: Sources.prior_schema
	pin: "0cf56a66e83fc05b32ea2762308ccf798d987a20a870f614ba7ea700f8f0619f"
}).verified
let newSchema = (#RolePinnedYAML & {
	raw: Sources.rollout_schema
	pin: "1528c35b006b260b3f315dd1809f9adcf09f5114fa206580368f69ac2ce65613"
}).verified
let oldModel = (#RolePinnedYAML & {
	raw: Sources.deprecated_model
	pin: "695a23b8f4e36160b29d24a93507bc673e2681e3a41c4cd2627abfc7d98955de"
}).verified
let newModel = (#RolePinnedYAML & {
	raw: Sources.head_model
	pin: "45f126a0916f7cefdf885eb3d3315683ebe38fc8c6a8ac34a2a27ae61d6016c5"
}).verified

let mappings = [
	for change in newSchema.document.versions["1.37.0"].all.changes
	for from, target in change.rename_attributes.attribute_map if from == oldKey {target},
] & [newKey]
let previous = [
	for group in oldModel.document.groups for attr in group.attributes if attr.id == oldKey {attr},
] & [_]
let current = [
	for group in newModel.document.groups for attr in group.attributes if attr.id == newKey {attr},
] & [_]
let oldType = previous[0].type & #AttributeType & "string"
let newType = current[0].type & #AttributeType & "string[]"
_roleEvolutionVerified: true & (
			oldSchema.document.schema_url == fromVersion &&
	newSchema.document.schema_url == toVersion &&
	len(mappings) == 1 &&
	oldType == "string" && newType == "string[]")

#OldRoleRecord: {
	schema_url: fromVersion
	record_id:  string & !=""
	attributes: [] | [{
		key: oldKey
		value: {kind: "string", value: string}
	}]
}

#NewRoleRecord: {
	schema_url: toVersion
	record_id:  string & !=""
	attributes: [] | [{
		key: newKey
		value: {kind: "string_array", value: [...string]}
	}]
}

// This typed, single-field projection is not an OTLP transform or a
// deployment rollback receipt. An empty attribute list means absence;
// an explicit [], ["", ...] value remains an array and is not absence.
roleEvolutionRecord?: ({
	direction: "forward"
	value:     #OldRoleRecord
} | {
	direction: "reverse"
	value: #NewRoleRecord & {attributes: [] | [{value: value: [string]}]}
})

if _roleEvolutionVerified {
	roleEvolutionPlan: {
		mapping_version: "weaver.cue/enduser-role-evolution/1"
		source_ref:      "7fe537301d17919af7d7eb65b32e9be35da2c497"
		mode:            "conditionally_reversible"
		compatibility:   "transform_required"
		from:            fromVersion
		to:              toVersion
		operation: {
			from: {key: oldKey, type: oldType}
			to: {key: mappings[0], type: newType}
			forward:       "wrap_scalar_in_singleton"
			reverse:       "unwrap_singleton"
			inverse_scope: "absent_or_exactly_one_string"
		}
		deployment_rollback_proven: false
		source_hashes: {
			prior_schema:     oldSchema.sha256
			rollout_schema:   newSchema.sha256
			deprecated_model: oldModel.sha256
			head_model:       newModel.sha256
		}
	}
	if roleEvolutionRecord != _|_ {
		let record = roleEvolutionRecord
		if record.direction == "forward" {
			roleEvolutionResult: #NewRoleRecord & {
				record_id: record.value.record_id
				attributes: [
					for a in record.value.attributes {
						key: newKey
						value: {kind: "string_array", value: [a.value.value]}
					},
				]
			}
		}
		if record.direction == "reverse" {
			roleEvolutionResult: #OldRoleRecord & {
				record_id: record.value.record_id
				attributes: [
					for a in record.value.attributes {
						key: oldKey
						value: {kind: "string", value: a.value.value[0]}
					},
				]
			}
		}
	}
}
