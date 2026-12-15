@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

_stagedSpanInput: {
	stagedDependencyGraphInput!: #StagedDependencyGraphInput
	stagedDependencyWire!: [#DependencyGraphURL]: #StagedWire
	stagedDependencySymbols!: [#StagedBaseKey & {kind: "span"}]
}

stagedDependencyGraphInput: _stagedSpanInput.stagedDependencyGraphInput
stagedDependencyWire:       _stagedSpanInput.stagedDependencyWire
stagedDependencySymbols:    _stagedSpanInput.stagedDependencySymbols
