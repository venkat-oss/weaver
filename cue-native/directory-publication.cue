@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

// Publication defaults an omitted stability without changing the authored manifest.
_directoryManifests!: [{...}]
if _directoryManifests[0].stability == _|_ {
	publication: stability: "development"
}
