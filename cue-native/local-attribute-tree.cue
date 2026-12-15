@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package generator

import (
	"list"
	"strings"
)

#Attribute: {key!: string, brief!: string}

#Namespace: {
	root_namespace!: string
	attributes!: [...#Attribute]
}
#File: {
	path!:     string & =~"^attributes/[a-z][a-z0-9_-]{0,31}[.]md$"
	contents!: string
	if path =~ "^attributes/(con|prn|aux|nul|com[1-9]|lpt[1-9])[.]" {error("reserved path")}
	if len(contents) > 65536 {error("file byte budget")}
}
#Context: {version!: "weaver.generator.attribute-namespaces/v1", namespaces!: [...#Namespace]}
#Parameters: {include_namespace: *"" | string}
#Plan: {
	version!: "weaver.generator.attribute-tree/v1"
	files!: [#File, ...#File] & list.MaxItems(16)
	if !list.UniqueItems([for file in files {file.path}]) {error("duplicate file path")}
	if len(strings.Join([for file in files {file.contents}], "")) > 262144 {error("plan byte budget")}
}
generatorInput:      #Context
generatorParameters: #Parameters
generatorOutput:     #Plan
