// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

#DependencyGraphURL: #SchemaURL & =~"/(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)$"

// Package evidence, not a second symbol catalog. A manifest establishes
// direct edges. A resolved package establishes its selected wire closure,
// not the edges that produced it. Absent is unknown, [] is known empty.
#DependencyPackageEvidence: {
	direct?: [...#DependencyGraphURL] & list.UniqueItems()
	wire_closure?: [...#DependencyGraphURL] & list.UniqueItems()
}
#DependencyGraphEvidence: {
	root_schema_url: #DependencyGraphURL
	direct: [...#DependencyGraphURL] & list.UniqueItems()
	packages: [#DependencyGraphURL]: #DependencyPackageEvidence
}
#SelectedDependencyGraph: {
	root_schema_url: #DependencyGraphURL
	direct: [...#DependencyGraphURL] & list.UniqueItems()
	observed: [#DependencyGraphURL]: [...#DependencyGraphURL] & list.UniqueItems()
	selected_by_family: [string]: #DependencyGraphURL
	closure: [...#DependencyGraphURL] & list.UniqueItems()
}

// Recursion follows only observed direct edges. In a published-only
// graph a missing package or missing manifest ends traversal; it is not
// evidence that the omitted node has no edges.
#ObserveDependencyBranch: {
	evidence: #DependencyGraphEvidence
	url:      #DependencyGraphURL
	ancestors: [...string]
	let currentURL = url
	let currentEvidence = evidence
	let path = ancestors
	let release = #ReleaseURL & {url: currentURL}
	trace: [...#DependencyGraphURL]
	// Match the authored stock resolver's ten-node DFS budget when
	// optional observed evidence is supplied beyond package boundaries.
	if len(path) >= 10 {
		trace: error("observed dependency path exceeds ten registry nodes at \(currentURL)")
	}
	if list.Contains(path, release.family) {
		trace: error("circular dependency at \(currentURL)")
	}
	if len(path) < 10 && !list.Contains(path, release.family) && len([for component in release.numbers if component >= 0 {component}]) == 3 {
		let nodes = [for k, package in currentEvidence.packages if k == currentURL {package}]
		let children = [for package in nodes for k, links in package if k == "direct" for link in links {link}]
		trace: list.Concat([
			[currentURL],
			for child in children {
				let next = #ObserveDependencyBranch & {
					evidence: currentEvidence
					url:      child
					ancestors: list.Concat([path, [release.family]])
				}
				next.trace
			},
		])
	}
}

#SelectDependencyGraph: {
	input: #DependencyGraphEvidence
	let root = #ReleaseURL & {url: input.root_schema_url}
	let roots = input.direct

	// Pinned stock treats direct package URLs and their published closures
	// as the candidates. Observed history never chooses a version.
	let claimed = list.Concat([
		roots,
		for url in roots {
			// Required on each direct pre-resolved package; absent can't
			// silently collapse to the empty list.
			input.packages[url].wire_closure
		},
	])
	let releaseURLs = {for url in claimed {(url): true}}
	let releases = [for candidateURL, _ in releaseURLs {(#ReleaseURL & {url: candidateURL})}]
	let families = {for release in releases {(release.family): true}}
	let selected = {
		for family, _ in families {
			let familyReleases = [for release in releases if release.family == family {release}]
			let majors = {for release in familyReleases {("\(release.numbers[0])"): true}}
			(family): _
			if len(majors) != 1 {
				(family): error("incompatible dependency majors for \(family)")
			}
			if root.family == family {
				(family): error("dependency closure includes root family \(family)")
			}
			if len(majors) == 1 && root.family != family {
				let winners = [
					for release in familyReleases
					let newer = [
						for rival in familyReleases
						if rival.numbers[1] > release.numbers[1] ||
							(rival.numbers[1] == release.numbers[1] && rival.numbers[2] > release.numbers[2]) {
							rival.url
						},
					]
					if len(newer) == 0 && len([for component in release.numbers if component >= 0 {component}]) == 3 {release.url},
				] & [#DependencyGraphURL]
				(family): winners[0]
			}
		}
	}
	let knownEdges = {
		(input.root_schema_url): roots
		for url, package in input.packages
		for k, children in package if k == "direct" {
			(url): children
		}
	}

	// Force known-edge cycle/depth checks before exporting any selection.
	let traversed = list.Concat([
		for directURL in roots {
			let branch = #ObserveDependencyBranch & {
				evidence: input
				url:      directURL
				ancestors: [root.family]
			}
			branch.trace
		},
	])
	output: #SelectedDependencyGraph & {
		if len(traversed) >= len(roots) && len([for component in root.numbers if component >= 0 {component}]) == 3 {
			root_schema_url:    input.root_schema_url
			direct:             roots
			observed:           knownEdges
			selected_by_family: selected
			closure: list.SortStrings([for _, url in selected {url}])
		}
	}
}
dependencyGraphInput: #DependencyGraphEvidence
dependencyGraph: (#SelectDependencyGraph & {input: dependencyGraphInput}).output
