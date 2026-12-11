// SPDX-License-Identifier: Apache-2.0

//! Read package artifacts for the bounded staged dependency CUE projection.

use std::collections::BTreeSet;
use std::fs;
use std::io::{self, Write};
use std::path::{Component, Path, PathBuf};
use std::process::Command;

use clap::Args;
use serde::Deserialize;
use weaver_common::diagnostic::DiagnosticMessages;

use crate::registry::cue::cue_error;
use crate::{DiagnosticArgs, ExitDirectives};

/// Read independently obtained package artifacts. No remote fetch or package
/// generation is performed; the JSON report is written only after validation.
#[derive(Debug, Args)]
pub struct VerifyDependenciesArgs {
    /// JSON request with root_manifest, providers, and symbols.
    /// Artifact paths are relative to the request directory.
    #[arg(long)]
    request: PathBuf,

    #[command(flatten)]
    pub(crate) diagnostic: DiagnosticArgs,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Request {
    root_manifest: PathBuf,
    providers: Vec<Provider>,
    symbols: Vec<Symbol>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Provider {
    manifest: PathBuf,
    wire: PathBuf,
}

#[derive(Deserialize, serde::Serialize)]
#[serde(deny_unknown_fields)]
struct Symbol {
    kind: String,
    id: String,
    namespace: String,
}

pub(super) fn command(args: &VerifyDependenciesArgs) -> Result<ExitDirectives, DiagnosticMessages> {
    let request: Request =
        serde_json::from_slice(&fs::read(&args.request).map_err(cue_error)?).map_err(cue_error)?;
    let base = args.request.parent().unwrap_or_else(|| Path::new("."));
    let stage = tempfile::tempdir().map_err(cue_error)?;
    let mut artifacts = Artifacts {
        base,
        stage: stage.path(),
        seen: BTreeSet::new(),
        inputs: Vec::new(),
    };
    artifacts.load(&request.root_manifest, "rootManifest")?;
    let mut rows = String::new();
    for (i, provider) in request.providers.iter().enumerate() {
        artifacts.load(&provider.manifest, &format!("manifest{i}"))?;
        artifacts.load(&provider.wire, &format!("wire{i}"))?;
        rows.push_str(&format!("{{manifest: _manifest{i}, wire: _wire{i}}},\n"));
    }
    let symbols = serde_json::to_string(&request.symbols).map_err(cue_error)?;
    let input = stage.path().join("request.cue");
    fs::write(
        &input,
        format!("package registry\n_cliProviders: [{rows}]\nstagedDependencySymbols: {symbols}\n"),
    )
    .map_err(cue_error)?;
    artifacts.inputs.push(input);
    for (file, source) in [
        (
            "registry.cue",
            include_str!("../../cue-native/registry.cue"),
        ),
        (
            "staged_dependency_graph.cue",
            include_str!("../../cue-native/staged-dependency-graph.cue"),
        ),
        (
            "staged_dependency_payload.cue",
            include_str!("../../cue-native/staged-dependency-payload.cue"),
        ),
        (
            "verify_dependencies.cue",
            include_str!("../../cue-native/verify-dependencies.cue"),
        ),
    ] {
        let destination = stage.path().join(file);
        fs::write(&destination, source).map_err(cue_error)?;
        artifacts.inputs.push(destination);
    }
    let bytes = artifacts.run(
        Command::new("cue")
            .args(["export", "-e", "stagedDependencyPayload", "--out", "json"])
            .args(&artifacts.inputs),
        "could not verify staged dependencies",
    )?;
    io::stdout().lock().write_all(&bytes).map_err(cue_error)?;
    Ok(ExitDirectives {
        exit_code: 0,
        warnings: None,
    })
}

struct Artifacts<'a> {
    base: &'a Path,
    stage: &'a Path,
    seen: BTreeSet<PathBuf>,
    inputs: Vec<PathBuf>,
}

impl Artifacts<'_> {
    fn load(&mut self, requested: &Path, name: &str) -> Result<(), DiagnosticMessages> {
        let mut path = self.base.to_path_buf();
        let mut components = requested.components().peekable();
        while let Some(component) = components.next() {
            let Component::Normal(part) = component else {
                return Err(cue_error(format!(
                    "expected an artifact path below the request directory: {}",
                    requested.display()
                )));
            };
            path.push(part);
            let ty = fs::symlink_metadata(&path)
                .map_err(|err| cue_error(format!("could not read {}: {err}", path.display())))?;
            if (components.peek().is_some() && !ty.is_dir())
                || (components.peek().is_none() && !ty.is_file())
            {
                return Err(cue_error(format!(
                    "expected a regular artifact file without symlinks: {}",
                    path.display()
                )));
            }
        }
        if requested.as_os_str().is_empty() || !self.seen.insert(path.clone()) {
            return Err(cue_error(format!(
                "empty or repeated artifact path: {}",
                requested.display()
            )));
        }
        let bytes = fs::read(&path)
            .map_err(|err| cue_error(format!("could not read {}: {err}", path.display())))?;
        // Reject ambiguous YAML before CUE import, but preserve all original
        // bytes (including exact integers) as the source of witness values.
        let mut options = serde_saphyr::Options::default();
        options.duplicate_keys = serde_saphyr::DuplicateKeyPolicy::Error;
        options.merge_keys = serde_saphyr::MergeKeyPolicy::Error;
        options.reject_unsupported_tags = true;
        let _: serde_json::Value = serde_saphyr::from_slice_with_options(&bytes, options)
            .map_err(|err| cue_error(format!("invalid YAML artifact {}: {err}", path.display())))?;
        let source = self.stage.join(format!("{name}.yaml"));
        let output = self.stage.join(format!("{name}.cue"));
        fs::write(&source, bytes).map_err(cue_error)?;
        let _ = self.run(
            Command::new("cue")
                .args(["import", "-p", "registry", "--list", "-l"])
                .arg(format!("_{name}:"))
                .arg("yaml:")
                .arg(source)
                .arg("-o")
                .arg(&output),
            &format!("could not import {}", path.display()),
        )?;
        self.inputs.push(output);
        Ok(())
    }

    fn run(&self, command: &mut Command, context: &str) -> Result<Vec<u8>, DiagnosticMessages> {
        let result = command
            .current_dir(self.stage)
            .env("CUE_REGISTRY", "none")
            .env("CUE_CACHE_DIR", self.stage.join("cue-cache"))
            .output()
            .map_err(|err| cue_error(format!("{context}: {err}")))?;
        if !result.status.success() {
            return Err(cue_error(format!(
                "{context}: {}",
                String::from_utf8_lossy(&result.stderr).trim()
            )));
        }
        Ok(result.stdout)
    }
}
