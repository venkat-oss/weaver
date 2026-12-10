// SPDX-License-Identifier: Apache-2.0

//! Compatibility boundary for builds that omit Regorus. No evaluation path returns findings.

use std::path::Path;
use std::time::Duration;

use serde::Serialize;
use serde_json::Value;

use crate::{Error, FindingMatcher, PolicyFinding, PolicyStage};

/// Opaque non-evaluating compatibility handle. Check capability before preparing policies.
#[derive(Clone, Default)]
pub struct Engine;

impl Engine {
    /// Creates the compatibility handle. Calling any fallible operation returns unavailable.
    #[must_use]
    pub fn new() -> Self {
        Self
    }

    /// There is no evaluator timer to configure in this build.
    pub fn set_execution_timer(&mut self, _limit: Option<Duration>) {}

    /// There is no evaluator output to filter in this build.
    pub fn set_finding_filters(&mut self, _filters: Vec<FindingMatcher>) {}

    /// There is no evaluator to instrument in this build.
    pub fn enable_coverage(&mut self) {}

    /// Refuses to load a policy.
    pub fn add_policy(&mut self, _path: &str, _rego: &str) -> Result<String, Error> {
        Err(Error::RegoUnavailable)
    }

    /// Refuses to read a policy file or directory.
    pub fn add_policy_from_file_or_dir<P: AsRef<Path>>(
        &mut self,
        _policy_path: P,
    ) -> Result<(), Error> {
        Err(Error::RegoUnavailable)
    }

    /// Refuses to read or load policy data.
    pub fn add_data_from_file_or_dir(&mut self, _pattern: &str) -> Result<(), Error> {
        Err(Error::RegoUnavailable)
    }

    /// Refuses to read or load a policy file.
    pub fn add_policy_from_file<P: AsRef<Path>>(&mut self, _path: P) -> Result<String, Error> {
        Err(Error::RegoUnavailable)
    }

    /// Refuses to read or load a policy directory.
    pub fn add_policies<P: AsRef<Path>>(&mut self, _dir: P, _glob: &str) -> Result<usize, Error> {
        Err(Error::RegoUnavailable)
    }

    /// No packages are loaded in the compatibility handle.
    #[must_use]
    pub fn policy_package_count(&self) -> usize {
        0
    }

    /// Refuses to add policy data.
    pub fn add_data<T: Serialize>(&mut self, _data: &T) -> Result<(), Error> {
        Err(Error::RegoUnavailable)
    }

    /// The compatibility handle cannot store any policy data.
    pub fn clear_data(&mut self) {}

    /// Refuses policy input.
    pub fn set_input<T: Serialize>(&mut self, _input: &T) -> Result<(), Error> {
        Err(Error::RegoUnavailable)
    }

    /// The compatibility handle cannot store any policy input.
    pub fn set_input_value(&mut self, _input: InputValue) {}

    /// Forces callers using this predicate to reach the typed refusal in `check`.
    #[must_use]
    pub fn has_stage(&self, _stage: PolicyStage) -> bool {
        true
    }

    /// Refuses evaluation rather than reporting an empty finding list.
    pub fn check(&mut self, _stage: PolicyStage) -> Result<Vec<PolicyFinding>, Error> {
        Err(Error::RegoUnavailable)
    }
}

/// Opaque policy input placeholder for callers that share type signatures across builds.
#[derive(Debug, Clone)]
pub struct InputValue(());

impl InputValue {
    /// An inert null marker.
    #[must_use]
    pub fn null() -> Self {
        Self(())
    }

    /// This build cannot prepare a value for policy evaluation.
    pub fn from_json(_json: Value) -> Result<Self, Error> {
        Err(Error::RegoUnavailable)
    }

    /// Builds an inert object marker without evaluating the iterator.
    #[must_use]
    pub fn object<'a>(_fields: impl IntoIterator<Item = (&'a str, InputValue)>) -> Self {
        Self(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn never_interprets_unavailable_as_a_policy_pass() {
        let mut engine = Engine::new();
        assert!(engine.has_stage(PolicyStage::BeforeResolution));
        assert!(matches!(
            engine.add_policy_from_file_or_dir("missing-path"),
            Err(Error::RegoUnavailable)
        ));
        assert!(matches!(
            engine.check(PolicyStage::BeforeResolution),
            Err(Error::RegoUnavailable)
        ));
    }
}
