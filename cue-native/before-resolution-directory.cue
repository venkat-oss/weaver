// SPDX-License-Identifier: Apache-2.0

package registry

_directoryAuthoringPolicy: #BeforeResolutionPolicy
directoryBeforeResolutionFindings: [
	for file in _directoryFiles
	for violation in (#CheckBeforeResolution & {
		source: _directoryDefinitions[file][0]
		policy: _directoryAuthoringPolicy
	}).findings {
		filename: file
		finding: {
			id:          violation.id
			level:       "violation"
			signal_type: "metric"
			signal_name: violation.metric
			message:     "Attribute '\(violation.attribute)' must specify requirement_level."
			context: {
				phase:     "before_resolution"
				attribute: violation.attribute
				path:      violation.path
			}
		}
	},
]
