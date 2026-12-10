// SPDX-License-Identifier: Apache-2.0

package registry

mixedRelayInput: #MixedRelayInput
mixedRelaySelectorProjection: (#MixedRelaySelection & {input: mixedRelayInput}).output
