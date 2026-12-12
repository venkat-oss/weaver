@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import (
	hash "crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"encoding/yaml"
	"list"
	"strings"
)

#V1ArchiveVirtualPath: string & =~"^[^/\\\\]+(/[^/\\\\]+)*\\.(yaml|yml)$" & !~"[[:cntrl:]]"

// Logical path => [diagnostic path, frozen original UTF-8 YAML].
_v1ArchiveInputs: [#V1ArchiveVirtualPath]: [string & !="", string]
_v1ArchiveNames: list.SortStrings([for name, _ in _v1ArchiveInputs {name}])
_v1ArchiveSources: [for row in mixedStage.mixedInputSources {row.path}] & list.UniqueItems()

v1SourceArchive: {
	format:        "weaver-authored-source/1"
	source_format: "definition/1"
	inventory: _v1ArchiveNames & [...#V1ArchiveVirtualPath]
	if len(inventory) != len(_v1ArchiveSources) {error("V1 source archive has missing or unexpected input")}
	sources: [for i, key in inventory {
		let raw = _v1ArchiveInputs[key][1]
		let typedSource = mixedStage.mixedInputSources[i]
		let origin = typedSource.path & _v1ArchiveInputs[key][0]
		if len([for part in strings.Split(key, "/") if part == "." || part == ".." {part}]) != 0 {
			error("invalid V1 source archive virtual path")
		}
		if origin != "" {
			if json.Marshal(yaml.UnmarshalStream(raw)) != json.Marshal([typedSource.definition]) {
				error("V1 source archive bytes do not match validated source")
			}
			path:        key
			byte_length: len(raw)
			sha256:      hex.Encode(hash.Sum256(raw))
			raw_utf8:    raw
		}
	}]
}
