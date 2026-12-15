@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package generator

import "list"

import "strings"

#Context: {version!: "weaver.generator.context/v1", schema_url!: string}
#Parameters: {
	include_details: *false | bool
	heading!:        string & =~"^[A-Za-z ]{1,40}$"
}
#File: {
	path!:     string & =~"^[a-z][a-z0-9_-]{0,31}[.](txt|md)$"
	contents!: string
	if path =~ "^(con|prn|aux|nul|com[1-9]|lpt[1-9])[.]" {error("reserved name")}
	if len(contents) > 65536 {error("file exceeds the 64 KiB byte budget")}
}
#Plan: {
	version!: "weaver.generator.files/v1"
	files!: [#File, ...#File] & list.MaxItems(16)
	let paths = [for file in files {file.path}]
	if !list.UniqueItems(paths) {error("duplicate file path")}
	if len(strings.Join([for file in files {file.contents}], "")) > 262144 {
		error("plan exceeds the 256 KiB byte budget")
	}
}
generatorInput:      #Context
generatorParameters: #Parameters
generatorOutput:     #Plan
