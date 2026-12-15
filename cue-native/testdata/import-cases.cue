@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

input: _
duplicateAttribute: {
	file_format: input.file_format
	attributes: list.Concat([input.attributes, [input.attributes[0]]])
	metrics: input.metrics
}
duplicateReference: {
	file_format: input.file_format
	attributes:  input.attributes
	metrics: [{
		for k, v in input.metrics[0] if k != "attributes" {
			(k): v
		}
		attributes: list.Concat([input.metrics[0].attributes, [input.metrics[0].attributes[0]]])
	}]
}
