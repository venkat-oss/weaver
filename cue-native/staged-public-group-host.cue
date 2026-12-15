@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

// Same artifact labels and normalized checks as the existing staged
// request. Only the host selects this projection after frozen source decode.
_stagedArtifactPurpose:     "public_group"
_stagedSelectorsManifest:   [#StagedGroupRootAuthority]
_stagedSelectorsDefinition: [#StagedAuthoredDirectGroupDefinition]
stagedGroupRootAuthority:   _stagedSelectorsManifest[0]
stagedAuthoredDirectGroup:  _stagedSelectorsDefinition[0]

_rootManifest: [{
	file_format:  "manifest/2.0"
	schema_url:   stagedGroupRootAuthority.schema_url
	dependencies: [for pin in stagedGroupRootAuthority.dependencies {{schema_url: pin.schema_url}}]
}]

// Keep the host ingress at the actually witnessed published-leaf scope,
// regardless of the number of direct pins. A published history or relay
// remains the responsibility of a future, separately qualified contract.
let graph = stagedDependencyGraph
stagedAuthoredDirectGroupSeed: {
	for pin in graph.direct if len(graph.observed[pin]) > 0 {
		error("staged public groups require closed direct published artifacts: \(pin)")
	}
}
