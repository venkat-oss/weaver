@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

// A local host stages one original YAML document list per basename. Its
// separate path map supplies provenance, not input data or wire ownership.
_legacyDirectoryDocuments: [string]: [...{...}]
_legacyDirectoryPaths: [string]: string & !=""
_legacyDirectoryNames: list.SortStrings([
	for name, _ in _legacyDirectoryDocuments {name},
])

mixedSources: {
	for name in _legacyDirectoryNames {
		(name): (_legacyDirectoryPaths[name]): _legacyDirectoryDocuments[name]
	}
}
_mixedRetainsAuthoredSources: true
// Select the V1 source lane explicitly; a V2 file is not a partial V1 match.
if len(_v1BodyProjectionBoundaries) == 0 {
	mixedStage: validation: legacy_directory_format: [
		for input in _mixedInputs {
			source: input.path
			for key, value in input.definition if key == "file_format" {
				format: "definition/1" & value
			}
		},
	]
}

// A check-only lane must not hide source transformations requiring review.
localLegacyStage: mixedStage & {
	mixedImportDiagnostics?: _|_
}
