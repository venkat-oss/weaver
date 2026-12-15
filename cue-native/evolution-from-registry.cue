@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

// Direct CUE callers can derive the head from authored registry input.
// The Weaver host instead supplies an independently resolved snapshot.
evolutionHead: resolvedRegistry
