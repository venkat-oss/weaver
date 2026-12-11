// SPDX-License-Identifier: Apache-2.0

//! Startup-only advice compilation for CUE MCP.

use std::path::{Path, PathBuf};

use weaver_common::diagnostic::DiagnosticMessages;
use weaver_forge::v2::registry::ForgeResolvedRegistry;
use weaver_mcp::CueAdvicePlan;

use crate::registry::cue::cue_error;

pub(super) struct ExactRegistry {
    pub(super) registry: ForgeResolvedRegistry,
    pub(super) plan: CueAdvicePlan,
    pub(super) warnings: Option<DiagnosticMessages>,
}

#[cfg(not(target_os = "linux"))]
pub(super) fn load(
    _files: &[PathBuf],
    _policy: &Path,
    _data: Option<&Path>,
) -> Result<ExactRegistry, DiagnosticMessages> {
    Err(cue_error("bounded CUE MCP advice startup requires Linux"))
}

#[cfg(target_os = "linux")]
mod startup {
    use super::{cue_error, CueAdvicePlan, DiagnosticMessages, ExactRegistry, Path, PathBuf};
    use rustix::fs::{fstat, open, FileType, Mode, OFlags};
    use serde::{Deserialize, Serialize};
    use std::fs;
    use std::io::Read;
    use std::os::fd::AsRawFd;
    use std::process::Command;
    use weaver_semconv::schema_url::SchemaUrl;

    use crate::registry::cue::{forge_dependency_free_package, CueRegistry};

    const MODEL_MAX: u64 = 262_144;
    const POLICY_MAX: u64 = 65_536;
    const DATA_MAX: u64 = 32_768;

    // Open an inode without opening a device or FIFO for reading; only
    // reopen the same verified regular inode through its held descriptor.
    fn read_regular(
        path: &Path,
        extension: &str,
        limit: u64,
    ) -> Result<Vec<u8>, DiagnosticMessages> {
        if path.extension().is_none_or(|ext| ext != extension) {
            return Err(cue_error("unexpected CUE MCP startup input extension"));
        }
        let fd = open(
            path,
            OFlags::PATH | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            Mode::empty(),
        )
        .map_err(cue_error)?;
        let stat = fstat(&fd).map_err(cue_error)?;
        if FileType::from_raw_mode(stat.st_mode) != FileType::RegularFile {
            return Err(cue_error(
                "expected a regular CUE MCP startup file without symlinks",
            ));
        }
        let mut bytes = Vec::new();
        let _ = fs::File::open(format!("/proc/self/fd/{}", fd.as_raw_fd()))
            .map_err(cue_error)?
            .take(limit + 1)
            .read_to_end(&mut bytes)
            .map_err(cue_error)?;
        if u64::try_from(bytes.len()).map_err(cue_error)? > limit {
            return Err(cue_error("CUE MCP startup input exceeds its size bound"));
        }
        Ok(bytes)
    }

    #[derive(Deserialize)]
    #[serde(deny_unknown_fields)]
    struct PolicyEnvelope {
        #[serde(rename = "mcpAdvicePolicy")]
        policy: serde_json::Value,
    }

    #[derive(Default, Deserialize, Serialize)]
    #[serde(deny_unknown_fields)]
    struct AdviceData {
        attributes: Vec<String>,
    }

    fn export(stage: &Path, args: &[&str], input: &[&Path]) -> Result<Vec<u8>, DiagnosticMessages> {
        let result = Command::new("cue")
            .args(args)
            .args(input)
            .current_dir(stage)
            .env("CUE_REGISTRY", "none")
            .env("CUE_CACHE_DIR", stage.join("cue-cache"))
            .env_remove("CUE_MODULE")
            .env_remove("CUE_EXPERIMENT")
            .output()
            .map_err(cue_error)?;
        if !result.status.success() {
            return Err(cue_error(format!(
                "CUE MCP startup validation failed: {}",
                String::from_utf8_lossy(&result.stderr).trim()
            )));
        }
        Ok(result.stdout)
    }

    pub(super) fn load(
        files: &[PathBuf],
        policy: &Path,
        data: Option<&Path>,
    ) -> Result<ExactRegistry, DiagnosticMessages> {
        if !(1..=32).contains(&files.len()) {
            return Err(cue_error(
                "bounded CUE MCP advice requires 1 to 32 model files",
            ));
        }
        let stage = tempfile::tempdir().map_err(cue_error)?;
        let stage = stage.path();
        let models = files
            .iter()
            .enumerate()
            .map(|(index, path)| {
                let copy = stage.join(format!("model_{index}.cue"));
                fs::write(&copy, read_regular(path, "cue", MODEL_MAX)?).map_err(cue_error)?;
                Ok(copy)
            })
            .collect::<Result<Vec<_>, DiagnosticMessages>>()?;
        let policy_copy = stage.join("advice_source.cue");
        fs::write(&policy_copy, read_regular(policy, "cue", POLICY_MAX)?).map_err(cue_error)?;
        let encoded_policy = export(stage, &["export", "--out", "json"], &[&policy_copy])?;
        let PolicyEnvelope { policy } =
            serde_json::from_slice(&encoded_policy).map_err(cue_error)?;
        let advice_data = data
            .map(|path| -> Result<AdviceData, DiagnosticMessages> {
                serde_json::from_slice(&read_regular(path, "json", DATA_MAX)?).map_err(cue_error)
            })
            .transpose()?
            .unwrap_or_default();

        let snapshot = CueRegistry::snapshot_offline(
            &models,
            None,
            &[(
                "package.cue",
                include_str!("../../../cue-native/package.cue"),
            )],
        )?;
        let closure: Vec<SchemaUrl> = snapshot.export("resolvedRegistry.dependencies.closure")?;
        if !closure.is_empty() {
            return Err(cue_error(
                "bounded CUE MCP advice requires a dependency-free registry",
            ));
        }
        let warnings = snapshot.validate()?;
        let source = String::from_utf8(snapshot.export_raw("resolvedRegistry", "json")?)
            .map_err(cue_error)?;
        let registry =
            forge_dependency_free_package(snapshot.export("publicationArtifacts.resolved")?)?;
        // Frozen canonical JSON is the only registry input to plan evaluation.
        // Neither the source files nor the operator's CUE policy expressions
        // can unify with plan fields after this boundary.
        let plan_module = stage.join("advice_plan.cue");
        fs::write(
            &plan_module,
            include_str!("../../../cue-native/mcp-exact-advice-plan.cue"),
        )
        .map_err(cue_error)?;
        let plan_input = stage.join("advice_input.cue");
        let data = serde_json::to_string(&advice_data).map_err(cue_error)?;
        fs::write(
            &plan_input,
            format!(
                "package registry\nresolvedRegistry: {source}\n_mcpAdvicePolicy: {policy}\n_mcpAdviceData: {data}\n"
            ),
        )
        .map_err(cue_error)?;
        let plan_bytes = export(
            stage,
            &["export", "-e", "mcpExactAdvicePlan", "--out", "json"],
            &[&plan_module, &plan_input],
        )?;
        let plan = CueAdvicePlan::from_json(&plan_bytes).map_err(DiagnosticMessages::from_error)?;
        Ok(ExactRegistry {
            registry,
            plan,
            warnings,
        })
    }
}

#[cfg(target_os = "linux")]
pub(super) fn load(
    files: &[PathBuf],
    policy: &Path,
    data: Option<&Path>,
) -> Result<ExactRegistry, DiagnosticMessages> {
    startup::load(files, policy, data)
}
