@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

// Reuse the source contract without traversing the canonical registry.
// Missing requirement_level is observable here, unlike in resolved data.
_beforeResolutionDocuments: _beforeResolutionRawDocuments & [#V2Source]
_beforeResolutionConfig: #BeforeResolutionPolicy
beforeResolutionReport: {
	phase: "before_resolution"
	findings: (#CheckBeforeResolution & {
		raw:    _beforeResolutionRawDocuments[0]
		policy: _beforeResolutionConfig
	}).findings
	passed: len(findings) == 0
}
