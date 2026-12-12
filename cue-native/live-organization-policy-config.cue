@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package organization

import "strings"

#ForbiddenKeys: {
	[=~"^[a-z][a-z0-9]*([._][a-z0-9]+)*$"]: string & strings.MinRunes(1) & strings.MaxRunes(256)
}

liveAdvicePolicy: close({
	forbidden!: #ForbiddenKeys
})
