@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"list"
	"strings"
)

// This is normalized package-header evidence, not a new symbol catalog.
// A caller must decode each manifest and wire document independently, and
// retain their exact owner URLs. The wire dependencies are that package's
// selected closure, not its authored direct edges.
#StagedDependencyHeader: {
	schema_url!: #DependencyGraphURL
	dependencies!: [...#DependencyGraphURL] & list.UniqueItems()
}

#StagedDependencyGraphInput: {
	root_schema_url!: #DependencyGraphURL
	direct!: [...#DependencyGraphURL] & list.UniqueItems()
	packages!: [#DependencyGraphURL]: {
		manifest!: #StagedDependencyHeader
		wire!:     #StagedDependencyHeader
	}
}

stagedDependencyGraphInput: #StagedDependencyGraphInput

_stagedPackages: {
	for owner, row in stagedDependencyGraphInput.packages {
		(owner): {
			direct:       row.manifest.dependencies
			wire_closure: row.wire.dependencies
		}
	}
}

_stagedEvidence: #DependencyGraphEvidence & {
	root_schema_url: stagedDependencyGraphInput.root_schema_url
	direct:          stagedDependencyGraphInput.direct
	packages:        _stagedPackages
}

_stagedRootRelease: #ReleaseURL & {url: _stagedEvidence.root_schema_url}
_stagedOriginalURLs: {
	for directURL in _stagedEvidence.direct
	let branch = #ObserveDependencyBranch & {
		evidence: _stagedEvidence
		url:      directURL
		ancestors: [_stagedRootRelease.family]
	}
	for owner in branch.trace {(owner): true}
}

_stagedOriginalClosure: list.SortStrings([for owner, _ in _stagedOriginalURLs {owner}])
_stagedProvidedClosure: list.SortStrings([for owner, _ in _stagedPackages {owner}])

// Package aliases involving distinct schemes are outside this lane, even
// when their numeric versions differ. Choosing stock's order-sensitive
// equal-version aliases would otherwise conflate exact owner witnesses.
_stagedExactOwnersByFamily: {
	// An absent required root is diagnosed by the graph input, not
	// converted into a dynamic key by the scheme-alias check.
	if stagedDependencyGraphInput.root_schema_url != _|_
	for owner in list.Concat([[_stagedEvidence.root_schema_url], _stagedProvidedClosure]) {
		let parts = strings.Split(owner, "/")
		let scheme = parts[0]
		let family = strings.Join(list.Take(list.Drop(parts, 2), len(parts)-3), "/")
		(family): (owner): scheme
	}
}

// Reapply the pinned selector to each staged header, using that package as
// the local root. This makes a forged/missing wire edge fail even when a
// later package would supersede the version it claimed.
_stagedWireSelection: {
	for owner, row in _stagedPackages {
		(owner): {
			let packageGraph = #SelectDependencyGraph & {
				input: {
					root_schema_url: owner
					direct:          row.direct
					packages:        _stagedPackages
				}
			}
			claimed: list.SortStrings(row.wire_closure)
			selected: [for dep in packageGraph.output.closure {dep}]
		}
	}
}

_stagedRoot: #SelectDependencyGraph & {input: _stagedEvidence}

// Export-branch guards also require validation when the caller exports
// only this expression without an explicit vet of the whole package.
stagedDependencyGraph: {
	// Keep the historical raw graph serialization: this field precedes the selected graph.
	original_closure: _stagedOriginalClosure & _stagedProvidedClosure
	_stagedRoot.output...
	if _stagedOriginalClosure != _stagedProvidedClosure {
		original_closure: error("staged package set must match exact authored dependency closure")
	}
	for family, exact in _stagedExactOwnersByFamily {
		let schemes = {for _, scheme in exact {(scheme): true}}
		if len(schemes) != 1 {
			let candidates = list.SortStrings([for url, _ in exact {url}])
			error("unsupported dependency URL scheme aliases for \(family): \(strings.Join(candidates, ", "))")
		}
	}
	for owner, row in stagedDependencyGraphInput.packages if row.manifest.schema_url != owner || row.wire.schema_url != owner {
		error("staged package owner does not match manifest and wire for \(owner)")
	}
	for owner, result in _stagedWireSelection if result.claimed != result.selected {
		error("staged wire closure differs from witnessed selection for \(owner)")
	}
}
