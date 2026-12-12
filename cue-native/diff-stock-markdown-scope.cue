@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"encoding/json"
	"list"
	"struct"
)

// Presentation admission only: the existing renderer intentionally has no
// sections for groups or "updated"; this selector refuses instead of hiding
// either (or any future row type). Do not alter ordinary/all-off routing.
#ScopedStockDiffRow: (struct.MaxFields(2) & {
	type!: "added" | "removed"
	name!: string
}) | (struct.MaxFields(3) & {
	type!: "obsoleted" | "uncategorized"
	name!: string
	note!: string
}) | ((*(struct.MaxFields(3) & {note?: _|_}) | struct.MaxFields(4) & {note!: string | null}) & {
	type!:     "renamed"
	old_name!: string
	new_name!: string
})
#ScopedStockDiffRows: [...#ScopedStockDiffRow] & list.MaxItems(4096)
#ScopedStockDiffVersion: struct.MaxFields(1) & {semconv_version!: string}
#ScopedStockDiffContext: struct.MaxFields(3) & {
	baseline!: #ScopedStockDiffVersion
	head!:     #ScopedStockDiffVersion
	changes!: struct.MaxFields(6) & {
		registry_attributes!: #ScopedStockDiffRows
		attribute_groups!: []
		metrics!:   #ScopedStockDiffRows
		events!:    #ScopedStockDiffRows
		spans!:     #ScopedStockDiffRows
		resources!: #ScopedStockDiffRows
	}
}

// Keep the exported field defined on refusal so the evaluator must report
// the failing scope constraint, not an unrelated missing expression.
_scopedStockDiffContext: diffJSON & #ScopedStockDiffContext
diffMarkdownScopedStock: [if len(json.Marshal(_scopedStockDiffContext)) > 0 {
	diffMarkdownStock
}][0]
