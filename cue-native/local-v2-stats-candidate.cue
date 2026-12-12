@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package statscandidate

// Private qualification model, not a registry source or an executable entry
// point. Runtime receipts are independent verified build/install facts.
#SHA256: string & =~"^[0-9a-f]{64}$"
#RuntimeIdentity: {
	format:           "weaver-linux-pair/v1"
	target:           "linux/amd64"
	cueVersion:       "v0.17.1"
	cueArchiveSha256: "a39b0c97695069d95d276d99be0f5dbabb081d801bfdc9ba49b76efaf94e2369"
	cueSha256:        "b1e73b13d87ed1812de7626108324600f478b9b862bc926f9a360ffd01d19297"
	weaverSha256:     #SHA256
	launcherSha256:   #SHA256
}

#StatsInvocation: {
	explicit_local_directory: bool
	explicit_v2:              bool
	explicit_json:            bool
	local_yaml_only:          bool
	stdout_only:              bool
	diagnostics_stderr:       bool
	no_policy:                bool
	no_overrides:             bool
}

#LocalStatsPlan: {
	input: #StatsInvocation
	qualification: {
		profile: "unchanged"
	} | {
		profile:  "paired_candidate"
		expected: #RuntimeIdentity
		observed: #RuntimeIdentity
	}
	let request = input
	let selected = qualification
	result: {
		route: "explicit" | "unchanged" | "paired_candidate"
		if selected.profile == "unchanged" {
			if request.explicit_local_directory {route: "explicit"}
			if !request.explicit_local_directory {route: "unchanged"}
		}
		if selected.profile == "paired_candidate" {
			if selected.expected != selected.observed {
				error("paired local stats runtime identity mismatch")
			}
			if request.explicit_local_directory {route: "explicit"}
			if !request.explicit_local_directory {route: "paired_candidate"}
		}
		if route != "unchanged" {
			if !request.explicit_v2 || !request.explicit_json || !request.local_yaml_only ||
				!request.stdout_only || !request.diagnostics_stderr ||
				!request.no_policy || !request.no_overrides {
				error("local stats candidate requires explicit local V2 JSON stdout without overrides or policies")
			}
		}
	}
}

#Diagnostic: {
	diagnostic: {severity?: string, ...}
	error: _
}
#Warning: #Diagnostic & {diagnostic: severity: "Warning"}

#StatsEffect: {
	route: "explicit" | "paired_candidate"
	// A subprocess must either have a verified successful snapshot/export
	// or fail. No diagnostic, result, or fallback can invent success.
	staged: {
		exit_code: 0
		report:    string & !=""
		diagnostics: [...#Warning]
	} | {
		exit_code: int & >=1
		diagnostics: [#Diagnostic, ...#Diagnostic]
	}
	let admitted = route
	let finished = staged
	result: {
		exit_code: finished.exit_code
		if finished.exit_code == 0 {
			stdout: finished.report
			// Stock stats drops accumulated warnings after successful
			// reporting. The explicitly requested native route does not.
			if admitted == "explicit" {diagnostics: finished.diagnostics}
			if admitted == "paired_candidate" {diagnostics: []}
		}
		if finished.exit_code != 0 {
			diagnostics: finished.diagnostics
		}
	}
}

qualificationPlan: #LocalStatsPlan
qualificationEffect: #StatsEffect & {route: qualificationPlan.result.route}
