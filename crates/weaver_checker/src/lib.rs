// SPDX-License-Identifier: Apache-2.0

#![allow(rustdoc::broken_intra_doc_links)]
#![doc = include_str!("../README.md")]

use std::fmt::{Display, Formatter};
use std::time::Duration;

use miette::Diagnostic;
use serde::Serialize;

use weaver_common::diagnostic::{DiagnosticMessage, DiagnosticMessages};
use weaver_common::error::{format_errors, WeaverError};

use crate::Error::CompoundError;

mod finding;

// Import finding so we don't need to expose deeper into the crate.
pub use crate::finding::FindingLevel;
pub use crate::finding::PolicyFinding;
mod finding_modifier;
pub use finding_modifier::{FindingMatcher, FindingModifier, NameMatcher};

/// Default semconv rules/functions for the semantic convention registry.
pub const SEMCONV_REGO: &str = include_str!("../../../defaults/rego/semconv.rego");

/// An error that can occur while evaluating policies.
#[derive(thiserror::Error, Debug, Serialize, Diagnostic, Clone)]
#[must_use]
#[non_exhaustive]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Error {
    /// This build cannot evaluate legacy Rego policies.
    #[error("Rego evaluation is unavailable without legacy-rego support; use a supported CUE workflow or a Rego-enabled build")]
    RegoUnavailable,

    /// An invalid policy.
    #[error("Invalid policy file '{file}', error: {error}")]
    #[diagnostic(
        url("https://www.openpolicyagent.org/docs/latest/policy-language/"),
        help("Check the policy file for syntax errors.")
    )]
    InvalidPolicyFile {
        /// The file that caused the error.
        file: String,
        /// The error that occurred.
        error: String,
    },

    /// An unsupported policy path.
    #[error("Invalid policy path '{path}'")]
    #[diagnostic(help("The specified path is neither a file nor a directory.”"))]
    UnsupportedPolicyPath {
        /// The path that caused the error.
        path: String,
    },

    /// Unable to access policy path.
    #[error("Invalid policy path '{path}'")]
    #[diagnostic(help(
        "Verify that the specified path exists and has the appropriate permissions."
    ))]
    AccessDenied {
        /// The path that caused the error.
        path: String,
        /// The error that occurred.
        error: String,
    },

    /// An invalid glob pattern.
    #[error("Invalid glob pattern '{pattern}', error: {error}")]
    #[diagnostic(
        url("https://docs.rs/globset/latest/globset/"),
        help("Check the glob pattern for syntax errors.")
    )]
    InvalidGlobPattern {
        /// The glob pattern that caused the error.
        pattern: String,
        /// The error that occurred.
        error: String,
    },

    /// An invalid data.
    #[error("Invalid data, error: {error}")]
    #[diagnostic()]
    InvalidData {
        /// The error that occurred.
        error: String,
    },

    /// An invalid input.
    #[error("Invalid input, error: {error}")]
    #[diagnostic()]
    InvalidInput {
        /// The error that occurred.
        error: String,
    },

    /// Violation evaluation error.
    #[error("Violation evaluation error: {error}")]
    ViolationEvaluationError {
        /// The error that occurred.
        error: String,
    },

    /// A policy violation error.
    #[error("Policy violation: {violation}, provenance: {provenance}")]
    PolicyViolation {
        /// The provenance of the violation (URL or path).
        provenance: String,
        /// The violation.
        violation: Box<PolicyFinding>,
    },

    /// A container for multiple errors.
    #[error("{}", format_errors(.0))]
    #[diagnostic()]
    CompoundError(Vec<Error>),
}

impl WeaverError<Error> for Error {
    fn compound(errors: Vec<Error>) -> Error {
        Self::CompoundError(
            errors
                .into_iter()
                .flat_map(|e| match e {
                    Self::CompoundError(errors) => errors,
                    e => vec![e],
                })
                .collect(),
        )
    }
}

impl From<Error> for DiagnosticMessages {
    fn from(error: Error) -> Self {
        DiagnosticMessages::new(match error {
            CompoundError(errors) => errors
                .into_iter()
                .flat_map(|e| {
                    let diag_msgs: DiagnosticMessages = e.into();
                    diag_msgs.into_inner()
                })
                .collect(),
            _ => vec![DiagnosticMessage::new(error)],
        })
    }
}

/// A list of supported policy stages.
pub enum PolicyStage {
    /// Policies that are evaluated before resolution.
    BeforeResolution,
    /// Policies that are evaluated after resolution.
    AfterResolution,
    /// Policies that are evaluated between two registries the resolution phase.
    ComparisonAfterResolution,
    /// Policies that are evaluated to provide advice on samples.
    LiveCheckAdvice,
}

impl Display for PolicyStage {
    /// Returns the name of the policy stage.
    fn fmt(&self, f: &mut Formatter<'_>) -> std::fmt::Result {
        match self {
            PolicyStage::BeforeResolution => {
                write!(f, "before_resolution")
            }
            PolicyStage::AfterResolution => {
                write!(f, "after_resolution")
            }
            PolicyStage::ComparisonAfterResolution => {
                write!(f, "comparison_after_resolution")
            }
            PolicyStage::LiveCheckAdvice => {
                write!(f, "live_check_advice")
            }
        }
    }
}

/// Default wall-clock execution limit enforced per policy evaluation (30 seconds).
pub const DEFAULT_EXECUTION_TIME_LIMIT: Duration = weaver_common::limits::DEFAULT_DURATION_LIMIT;

/// Whether this build supports legacy Rego evaluation.
pub const REGO_AVAILABLE: bool = cfg!(feature = "rego");

/// Refuse unavailable Rego explicitly rather than treating it as an empty policy set.
pub fn require_rego() -> Result<(), Error> {
    if REGO_AVAILABLE {
        Ok(())
    } else {
        Err(Error::RegoUnavailable)
    }
}

#[cfg(feature = "rego")]
mod rego;
#[cfg(not(feature = "rego"))]
#[path = "rego_unavailable.rs"]
mod rego;

pub use rego::{Engine, InputValue};
