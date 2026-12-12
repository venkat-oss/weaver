@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

// Unlike a flattened closure, this witness has an independently observed
// manifest and wire pair for each hop. It does not discover packages.
diamondPackages: #DiamondPackageRoles
diamondOrder: ["short", "long"] | ["long", "short"]
diamondRoot: #DependencyGraphURL

#DiamondRead: {
	packages: #DiamondPackageRoles
	root:     #DependencyGraphURL
	order: ["short", "long"] | ["long", "short"]
	let p = packages
	let directURLs = [for role in order {p[role].manifest.schema_url}]
	let result = (#ReadSharedLeafDiamond & {packages: p, root: rootURL, providers: directURLs}).output
	let rootURL = root
	let metricID = result.metric_id
	let leafURL = result.owner
	let clean = result.metric
	let selected = result.graph
	output: {
		if len(metricID) > 0 {
			graph: selected
			symbol: (#BindDependencySymbol & {
				graph: selected
				key: {kind: "metric", namespace: "base", id: metricID}
				input: [for branchURL in directURLs {{via: branchURL, original_owner: leafURL}}]
			}).binding
			metric: clean
			manifest: {
				file_format:           "manifest/2.0"
				schema_url:            root
				stability:             "stable"
				resolved_registry_uri: "resolved.yaml"
				dependencies: [for branchURL in directURLs {{schema_url: branchURL}}]
			}
			resolved: {
				file_format: "resolved/2.0"
				schema_url:  root
				attribute_catalog: [
					for base in result.attribute_catalog {base & {provenance: {source: ownerIndex[0]}}},
				]
				dependencies: selected.closure
				let ownerIndex = [for i, owner in selected.closure if owner == leafURL {i}] & [int]
				let row = clean & {provenance: {source: ownerIndex[0]}}
				registry: {
					attributes: []
					attribute_groups: []
					spans: []
					metrics: [row]
					events: []
					entities: []
				}
				refinements: {
					spans: []
					metrics: [row & {id: metricID}]
					events: []
					entities: []
				}
			}
		}
	}
}

diamondRead: (#DiamondRead & {packages: diamondPackages, root: diamondRoot, order: diamondOrder}).output
