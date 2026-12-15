@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import (
	"list"
	"strings"
)

_searchPattern: string

// Search canonical local definitions once per key, not the v1 catalog's
// potentially repeated attribute copies. External definitions remain outside
// this projection even when a signal binds one.
_searchNames: list.SortStrings([
	for key, _ in resolvedRegistry.attributes.local
	if strings.Contains(key, _searchPattern) {key},
])
searchText: strings.Join(_searchNames, "\n")
