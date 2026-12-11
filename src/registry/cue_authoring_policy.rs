// SPDX-License-Identifier: Apache-2.0

//! Run the explicit V2 authoring policy on the already-staged YAML inputs.

use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

use serde::Deserialize;
use weaver_checker::{Error, PolicyFinding};
use weaver_common::diagnostic::{DiagnosticMessage, DiagnosticMessages};

use super::cue::cue_error;
use super::cue_directory_check::run;

#[derive(Deserialize)]
struct Finding {
    filename: String,
    finding: PolicyFinding,
}

#[derive(Deserialize)]
struct Report {
    findings: Vec<Finding>,
}

pub(super) fn check(
    temp: &Path,
    inputs: &[PathBuf],
    registry_path: &Path,
    policy: &Path,
) -> Result<(), DiagnosticMessages> {
    if policy.extension().and_then(|ext| ext.to_str()) != Some("cue")
        || !fs::symlink_metadata(policy).map_err(cue_error)?.is_file()
    {
        return Err(cue_error("expected a regular CUE authoring policy file"));
    }
    let mut staged = Vec::new();
    for (name, content) in [
        (
            "author_registry.cue",
            include_str!("../../cue-native/registry.cue"),
        ),
        (
            "author_import.cue",
            include_str!("../../cue-native/import-v2.cue"),
        ),
        (
            "author_directory.cue",
            include_str!("../../cue-native/directory-check.cue"),
        ),
        (
            "author_manifest.cue",
            include_str!("../../cue-native/directory-manifest.cue"),
        ),
        (
            "author_config.cue",
            include_str!("../../cue-native/before-resolution-policy-config.cue"),
        ),
        (
            "author_rule.cue",
            include_str!("../../cue-native/before-resolution-rule.cue"),
        ),
        (
            "author_phase.cue",
            include_str!("../../cue-native/before-resolution-directory.cue"),
        ),
    ] {
        let path = temp.join(name);
        fs::write(&path, content).map_err(cue_error)?;
        staged.push(path);
    }
    let local_policy = temp.join("author_policy.cue");
    let _ = fs::copy(policy, &local_policy).map_err(cue_error)?;
    // Only the scoped output of evaluation against the trusted policy
    // contract is used; the user file is never unified with source data.
    let encoded = run(
        temp,
        Command::new("cue")
            .args([
                "export",
                "--out",
                "json",
                "-e",
                "beforeResolutionPolicy & #BeforeResolutionPolicy",
            ])
            .arg(temp.join("author_config.cue"))
            .arg(local_policy),
        "could not evaluate CUE authoring policy",
    )?;
    let concrete_policy = String::from_utf8(encoded).map_err(cue_error)?;
    let concrete_path = temp.join("author_concrete.cue");
    fs::write(
        &concrete_path,
        format!("package registry\n_directoryAuthoringPolicy: {concrete_policy}\n"),
    )
    .map_err(cue_error)?;
    staged.push(concrete_path);
    let result = run(
        temp,
        Command::new("cue")
            .args([
                "export",
                "--out",
                "json",
                "-e",
                "{definitions: _directoryTypedDefinitions, findings: directoryBeforeResolutionFindings}",
            ])
            .args(&staged)
            .args(inputs),
        "could not check authored V2 directory",
    )?;
    // Exporting the definitions forces validation outside the findings'
    // selected metrics. The resolved source still uses the original snapshot.
    let report: Report = serde_json::from_slice(&result).map_err(cue_error)?;
    if report.findings.is_empty() {
        return Ok(());
    }
    Err(DiagnosticMessages::new(
        report
            .findings
            .into_iter()
            .map(|row| {
                DiagnosticMessage::new(Error::PolicyViolation {
                    provenance: registry_path.join(row.filename).display().to_string(),
                    violation: Box::new(row.finding),
                })
            })
            .collect(),
    ))
}
