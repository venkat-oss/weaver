@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

// Only this CLI adapter knows the physical artifact shape. It does not infer
// direct edges from a resolved document or project a new resolved registry.
#CLIDependencyManifest: {
	file_format!: "manifest/2.0"
	schema_url!:  #DependencyGraphURL
	dependencies?: [...{
		schema_url!: #DependencyGraphURL
		...
	}]
	...
}

#CLIDependencyWire: {
	file_format!: "resolved/2.0"
	schema_url!:  #DependencyGraphURL
	dependencies?: [...#DependencyGraphURL]
	...
}

_rootManifest: [#CLIDependencyManifest]
_cliProviders: [...{manifest: [#CLIDependencyManifest], wire: [#CLIDependencyWire]}]
_cliOwnerURLs: [for p in _cliProviders {p.manifest[0].schema_url}]
_cliOwnersOK:            list.UniqueItems(_cliOwnerURLs)
// The existing signal verifier requires at least one symbol. A private
// authored group adapter needs these same artifact checks, not a dummy
// symbol passed through the signal resolver.
_stagedArtifactPurpose: *"signal" | "public_group"
if _stagedArtifactPurpose == "signal" {
	stagedDependencySymbols: list.MinItems(1)
}
if _stagedArtifactPurpose == "public_group" {
	stagedDependencySymbols: []
}

stagedDependencyGraphInput: {
	if _rootManifest[0].file_format == "manifest/2.0" {
		root_schema_url: _rootManifest[0].schema_url
	}
	direct: [
		for k, deps in _rootManifest[0] if k == "dependencies"
		for dep in deps {dep.schema_url},
	]
	packages: {
		if !_cliOwnersOK {error("duplicate exact manifest owner in staged providers")}
		if _cliOwnersOK {
			for p in _cliProviders
			if p.manifest[0].file_format == "manifest/2.0" && p.wire[0].file_format == "resolved/2.0" {
				(p.manifest[0].schema_url): {
					manifest: {
						schema_url: p.manifest[0].schema_url
						dependencies: [
							for k, deps in p.manifest[0] if k == "dependencies"
							for dep in deps {dep.schema_url},
						]
					}
					wire: {
						schema_url: p.wire[0].schema_url
						dependencies: list.Concat([
							for k, deps in p.wire[0] if k == "dependencies" {deps},
						])
					}
				}
			}
		}
	}
}

stagedDependencyWire: {
	for p in _cliProviders {
		(p.manifest[0].schema_url): p.wire[0]
	}
}
