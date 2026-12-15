@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

// Standalone entry point for the same kernel used by resolvedRegistry.
dependencyGraphInput: #DependencyGraphEvidence
dependencyGraph: (#SelectDependencyGraph & {input: dependencyGraphInput}).output
