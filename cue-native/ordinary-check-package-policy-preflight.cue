@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0
package registry

import "strings"

// Test-only. Observations must describe one frozen source/config snapshot.
#OrdinaryPolicyPreflightInput: close({
	command:            "check" | "package"
	snapshot_inventory: "complete" | "unknown"
	local_source:       "flat_v2" | "other"
	effective: close({
		known:                bool
		skip:                 bool
		path_count:           int & >=0
		coverage:             bool
		explicit_timeout:     bool
		finding_filter_count: int & >=0
		explicit_cue_policy:  bool
		baseline:             bool
	})
	entries: [string & !=""]: "file" | "directory" | "symlink" | "other"
})

input: #OrdinaryPolicyPreflightInput
let regoPaths = [for path, kind in input.entries
	if kind == "file" && strings.HasSuffix(path, ".rego") {path}]
let cuePaths = [for path, kind in input.entries
	if kind == "file" && path == "registry-policy.cue" {path}]
let unsupportedPaths = [for path, kind in input.entries
	if kind != "file" || strings.Contains(path, "/") ||
		(!strings.HasSuffix(path, ".yaml") && !strings.HasSuffix(path, ".yml")) {path}]

let models = [for path, kind in input.entries
	if kind == "file" && !strings.Contains(path, "/") &&
		path != "manifest.yaml" && path != "manifest.yml" &&
		(strings.HasSuffix(path, ".yaml") || strings.HasSuffix(path, ".yml")) {path}]

// The affirmative outcome is additional oracle qualification, not permission
// to switch runtime engines by treating these facts as a full parity proof.
let eligibilityReasons = [
	if input.snapshot_inventory != "complete" {"InventoryUnconfirmed"},
	if input.local_source != "flat_v2" {"UnsupportedSource"},
	if !input.effective.known {"EffectivePolicyUnconfirmed"},
	if input.effective.skip {"ExplicitSkipSemantics"},
	if input.effective.path_count > 0 {"EffectiveLegacyPolicyPaths"},
	if input.effective.coverage || input.effective.explicit_timeout ||
		input.effective.finding_filter_count > 0 {"LegacyPolicyControls"},
	if input.effective.explicit_cue_policy {"ExplicitCUEPolicyRoute"},
	if input.effective.baseline {"BaselineRoute"},
	if len(regoPaths) > 0 {"ImplicitLegacyPolicy"},
	if len(cuePaths) > 0 {"DirectoryCUEPolicy"},
	if len(unsupportedPaths) > 0 {"OutsideFlatInventory"},
	if len(models) == 0 {"NoAuthoredModel"},
]
receipt: {
	command:             input.command
	reasons:             eligibilityReasons
	eligible_for_oracle: len(eligibilityReasons) == 0
	runtime_dispatch:    false
}
