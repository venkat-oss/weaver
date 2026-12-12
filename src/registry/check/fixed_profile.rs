// SPDX-License-Identifier: Apache-2.0

//! Explicit named profiles. These never select or approximate other policies.

use crate::registry::cue::{cue_error, CueRegistry};
use clap::ValueEnum;
use std::{fs, path::PathBuf};
use weaver_common::diagnostic::DiagnosticMessages;

#[cfg(target_os = "linux")]
pub(super) mod input;

#[derive(Clone, Copy, Debug, ValueEnum)]
pub(super) enum Profile {
    MetricNaming,
}

impl Profile {
    pub(super) fn provenance(self) -> &'static str {
        match self {
            Self::MetricNaming => "builtin:metric-naming",
        }
    }

    fn source(self) -> &'static str {
        match self {
            Self::MetricNaming => include_str!("../../../cue-native/profiles/metric-naming.cue"),
        }
    }
}

const LOCAL_SCOPE: (&str, &str) = (
    "fixed_profile_local_scope.cue",
    "package registry\nresolvedRegistry: dependencies: {direct: [], closure: []}\ndependencySelectorInput: {metrics: patterns: [], events: patterns: []}\n",
);

pub(super) fn check(
    profile: Profile,
    files: &[PathBuf],
) -> Result<Option<DiagnosticMessages>, DiagnosticMessages> {
    // Registry arguments are already gated. There is one regular caller-owned
    // source file. Canonical CUE validation evaluates only the offline snapshot.
    let [model] = files else {
        return Err(cue_error(
            "named CUE policy profile requires one local model",
        ));
    };
    let model = capture_source(model)?;

    let temp = tempfile::tempdir().map_err(cue_error)?;
    let policy = temp.path().join("fixed_metric_policy.cue");
    fs::write(&policy, profile.source()).map_err(cue_error)?;
    // Place the owned model bytes under a fixed name in the private CUE
    // staging tree. No following step receives the caller path.
    let mut registry = CueRegistry::snapshot_offline(
        &[],
        Some(&policy),
        &[LOCAL_SCOPE, ("fixed_profile_model.cue", &model)],
    )?;
    registry.set_policy_provenance(PathBuf::from(profile.provenance()));
    registry.validate()
}

fn capture_source(model: &std::path::Path) -> Result<String, DiagnosticMessages> {
    #[cfg(target_os = "linux")]
    {
        input::capture(model).map_err(cue_error)
    }
    #[cfg(not(target_os = "linux"))]
    {
        let _ = model;
        Err(cue_error(
            "named CUE policy profiles require Linux with openat2 and procfs",
        ))
    }
}
