@version(v0.18.0)

// SPDX-License-Identifier: Apache-2.0
package generator

import (
	"list"
	"regexp"
	"strings"
)

#TextLayer: {
	acronyms:  *[] | [...=~"^[A-Za-z0-9_]+$"]
	text_maps: *{} | {[string]: {[string]: string}}
}

#TextLine: {
	kind:  "acronym"
	value: =~"^[\t -~]*$"
} | {
	kind:      "map"
	map:       string
	value:     string
	fallback?: string
}

generatorParameters: close({})
#TextGenerator: {
	package_config: #TextLayer
	project_config: #TextLayer
	lines:          [#TextLine, ...#TextLine] & list.MaxItems(64)
}

textGenerator: #TextGenerator

// Layer conflicts are explicit rather than depending on declaration order.
// Conflicting case variants within a single acronym layer cannot unify.
_packageAcronyms: {for a in textGenerator.package_config.acronyms {

	"\(strings.ToLower(a))": a...
}}
_projectAcronyms: {for a in textGenerator.project_config.acronyms {

	"\(strings.ToLower(a))": a...
}}
// Include each normalized layer in the full package export so conflicts
// are caught before publishing, even if no output line reads the name.
generatorAcronymLayers: close({
	package: _packageAcronyms
	project: _projectAcronyms
})
// NOTE(cue-fix): the __reclose wrapper below may not be needed: it only closes
// the struct if one of the spread values in it is a closed struct.
_acronyms: __reclose({
	for k, v in _packageAcronyms if _projectAcronyms[k] == _|_ {

		"\(k)": v...
	}

	_projectAcronyms...
})
_projectMapNames: [for name, _ in textGenerator.project_config.text_maps {

	name...
}]
_textMaps: {
	for name, entries in textGenerator.package_config.text_maps if !list.Contains(_projectMapNames, name) {
		"\(name)": {for k, v in entries {

			"\(k)": v...
		}}
	}
	for name, entries in textGenerator.project_config.text_maps {
		"\(name)": {for k, v in entries {

			"\(k)": v...
		}}
	}
}

generatorOutput: close({
	out_md: strings.Join([
		for line in textGenerator.lines {
			if line.kind == "acronym" {
				strings.Join([for token in regexp.FindAll(#"[ \t]+|[A-Za-z0-9_]+|[^A-Za-z0-9_ \t]+"#, line.value, -1) {
					let normalized = strings.ToLower(token)
					if _acronyms[normalized] == _|_ {

						token...
					}
					if _acronyms[normalized] != _|_ {

						_acronyms[normalized]...
					}
				}], "")
			}
			if line.kind == "map" {
				let mapped = _textMaps[line.map][line.value]
				if mapped != _|_ {

					mapped...
				}
				if mapped == _|_ {
					if line.fallback != _|_ {

						line.fallback...
					}
					if line.fallback == _|_ {

						line.value...
					}
				}
			}
		},
	], "\n")
})
