// SPDX-License-Identifier: Apache-2.0

//! Snapshot CUE registry inputs before applying a command-specific projection.

use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

use serde::de::DeserializeOwned;
use weaver_checker::PolicyFinding;
use weaver_common::diagnostic::{DiagnosticMessage, DiagnosticMessages};
use weaver_config::{EffectivePolicyConfig, WeaverConfig};

use crate::registry::{Error, PolicyArgs, RegistryArgs};

pub(crate) fn cue_error(error: impl std::fmt::Display) -> DiagnosticMessages {
    Error::Config {
        error: format!("CUE registry: {error}"),
    }
    .into()
}

pub(crate) struct CueRegistry {
    _staging: tempfile::TempDir,
    paths: Vec<PathBuf>,
    policy: Option<PathBuf>,
}

impl CueRegistry {
    pub(crate) fn snapshot(
        files: &[PathBuf],
        policy: Option<&Path>,
        projections: &[(&str, &str)],
    ) -> Result<Self, DiagnosticMessages> {
        let staging = tempfile::tempdir().map_err(cue_error)?;
        let mut contract = vec![
            (
                "registry.cue",
                include_str!("../../cue-native/registry.cue"),
            ),
            (
                "materialized.cue",
                include_str!("../../cue-native/materialized.cue"),
            ),
        ];
        if policy.is_some() {
            contract.push((
                "package_policy.cue",
                include_str!("../../cue-native/package-policy.cue"),
            ));
        }
        let mut paths = contract
            .into_iter()
            .chain(projections.iter().copied())
            .map(|(name, source)| {
                let path = staging.path().join(name);
                fs::write(&path, source).map_err(cue_error)?;
                Ok(path)
            })
            .collect::<Result<Vec<_>, DiagnosticMessages>>()?;
        // All CUE invocations read the same snapshot of the standalone inputs.
        let inputs = files
            .iter()
            .map(PathBuf::as_path)
            .chain(policy)
            .enumerate()
            .map(|(index, path)| {
                if path.extension().is_none_or(|ext| ext != "cue") {
                    return Err(cue_error(format!(
                        "expected a CUE file: {}",
                        path.display()
                    )));
                }
                let meta = fs::metadata(path)
                    .map_err(|e| cue_error(format!("could not read {}: {e}", path.display())))?;
                if !meta.is_file() {
                    return Err(cue_error(format!(
                        "expected a regular CUE file: {}",
                        path.display()
                    )));
                }
                let input = staging.path().join(format!("input_{index}.cue"));
                let _ = fs::copy(path, &input)
                    .map_err(|e| cue_error(format!("could not read {}: {e}", path.display())))?;
                Ok(input)
            })
            .collect::<Result<Vec<_>, DiagnosticMessages>>()?;
        paths.extend(inputs);
        Ok(Self {
            _staging: staging,
            paths,
            policy: policy.map(Path::to_path_buf),
        })
    }

    fn run(&self, args: &[&str]) -> Result<Vec<u8>, DiagnosticMessages> {
        let result = Command::new("cue")
            .args(args)
            .args(&self.paths)
            .output()
            .map_err(|e| cue_error(format!("could not run cue on PATH: {e}")))?;
        if !result.status.success() {
            return Err(cue_error(format!(
                "cue {} failed ({}): {}",
                args[0],
                result.status,
                String::from_utf8_lossy(&result.stderr).trim()
            )));
        }
        Ok(result.stdout)
    }

    pub(crate) fn export<T: DeserializeOwned>(
        &self,
        expression: &str,
    ) -> Result<T, DiagnosticMessages> {
        let bytes = self.export_raw(expression, "json")?;
        serde_json::from_slice(&bytes).map_err(cue_error)
    }

    pub(crate) fn export_raw(
        &self,
        expression: &str,
        format: &str,
    ) -> Result<Vec<u8>, DiagnosticMessages> {
        self.run(&["export", "-e", expression, "--out", format])
    }

    pub(crate) fn validate(&self) -> Result<(), DiagnosticMessages> {
        let _ = self.run(&["vet", "-c"])?;
        if let Some(policy) = &self.policy {
            let findings: Vec<PolicyFinding> = self.export("packageFindings")?;
            if !findings.is_empty() {
                return Err(DiagnosticMessages::new(
                    findings
                        .into_iter()
                        .map(|finding| {
                            DiagnosticMessage::new(weaver_checker::Error::PolicyViolation {
                                provenance: policy.display().to_string(),
                                violation: Box::new(finding),
                            })
                        })
                        .collect(),
                ));
            }
        }
        Ok(())
    }
}

pub(crate) fn guard_cue_inputs(
    files: &[PathBuf],
    v2: bool,
    registry_args: &RegistryArgs,
    config: Option<&WeaverConfig>,
) -> Result<(), DiagnosticMessages> {
    if !v2 {
        return Err(cue_error("CUE registries require --v2"));
    }
    if files.is_empty() {
        return Err(cue_error("at least one CUE file is required"));
    }
    if registry_args.registry.is_some() || config.is_some_and(|c| c.registry.path.is_some()) {
        return Err(cue_error(
            "CUE files and a registry path are mutually exclusive",
        ));
    }
    Ok(())
}

pub(crate) fn guard_cue_registry(
    files: &[PathBuf],
    cue_policy: Option<&Path>,
    v2: bool,
    policy: &EffectivePolicyConfig,
    registry_args: &RegistryArgs,
    policy_args: &PolicyArgs,
    config: Option<&WeaverConfig>,
) -> Result<(), DiagnosticMessages> {
    guard_cue_inputs(files, v2, registry_args, config)?;
    if cue_policy.is_some() {
        if policy.skip_policies {
            return Err(cue_error(
                "cannot combine a CUE policy with policy skipping",
            ));
        }
        if policy_args.policies.is_some()
            || policy_args.policy_timeout.is_some()
            || policy.display_policy_coverage
            || config.is_some_and(|c| {
                c.policy.paths.is_some()
                    || c.policy.timeout.is_some()
                    || c.policy.finding_filters.is_some()
            })
        {
            return Err(cue_error("CUE registry policies do not support Weaver's Rego policy paths, timeout, coverage, or finding filters"));
        }
    } else if !policy.skip_policies {
        return Err(cue_error("the CUE backend cannot enforce Weaver policies; select --cue-policy-file, use a YAML registry, or explicitly disable policies with --skip-policies=true"));
    }
    Ok(())
}
