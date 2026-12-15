@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package generator

import (
	"list"
	"strings"
)

#Metric: {name!: string, brief!: string, instrument!: "counter" | "updowncounter" | "gauge" | "histogram", unit!: string}
#Namespace: {root_namespace!: string, metrics!: [#Metric, ...#Metric]}
#File: {
	path!: string & =~"^metrics/[a-z][a-z0-9_-]{0,31}[.]md$" & or([for ns in generatorInput.namespaces {"metrics/" + ns.root_namespace + ".md"}])
	contents!: string
	if path =~ "^metrics/(con|prn|aux|nul|com[1-9]|lpt[1-9])[.]" {error("reserved path")}
	if len(contents) > 65536 {error("file byte budget")}
}
#Plan: {
	version!: "weaver.generator.metric-tree/v1"
	files!: [#File, ...#File] & list.MaxItems(16)
	if !list.UniqueItems([for f in files {f.path}]) {error("duplicate file path")}
	if len(strings.Join([for f in files {f.contents}], "")) > 262144 {error("plan byte budget")}
}
generatorInput: close({version!: "weaver.generator.metric-namespaces/v1", namespaces!: [...#Namespace]})
generatorParameters: close({heading!: string & =~"^[A-Za-z ]{1,40}$", stable_only: *false | bool})
generatorOutput: #Plan
