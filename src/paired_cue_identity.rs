// SPDX-License-Identifier: Apache-2.0

//! Exact evaluator identity reported by the private installed-pair probe.

pub(crate) const SHA256: &str = "602b58e9e6573f5b0523dd7584027341ce70c6d397b75cb8b50913f4c008e296";

#[cfg(any(
    feature = "paired-local-v2-stats",
    all(
        feature = "paired-local-v2-stats-native-only",
        not(any(
            feature = "legacy-jinja",
            feature = "legacy-jq",
            feature = "legacy-rego"
        ))
    )
))]
pub(crate) fn print_probe(role: &str) {
    println!("{role}/v2\ncue-sha256:{SHA256}");
}
