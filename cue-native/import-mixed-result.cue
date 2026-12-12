@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

mixedStage: {
	source:   _
	overlays: _
	...
}
source:   mixedStage.source
registry: mixedStage.overlays
let canonical = registry
mixedImport: {
	registry: canonical
	for k, v in mixedStage if k == "mixedImportDiagnostics" || k == "mixedInputSources" {
		(k): v
	}
}
