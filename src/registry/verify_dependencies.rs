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

use crate::registry::cue::{cue_error, CueRegistry};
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
    let mut artifacts = Artifacts::new(base, stage.path());
    artifacts.load(&request.root_manifest, "rootManifest")?;
    let symbols = serde_json::to_string(&request.symbols).map_err(cue_error)?;
    artifacts.load_providers(
        &request.providers,
        &format!("stagedDependencySymbols: {symbols}"),
    )?;
    artifacts.attach_contracts(std::iter::once(REGISTRY_CONTRACT).chain(STAGED_CONTRACTS))?;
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

const REGISTRY_CONTRACT: (&str, &str) = (
    "registry.cue",
    include_str!("../../cue-native/registry.cue"),
);
const STAGED_CONTRACTS: [(&str, &str); 3] = [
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
];

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct StagedPublicationRequest {
    root_manifest: PathBuf,
    root_definition: PathBuf,
    providers: Vec<Provider>,
}

/// Supported authored staged publications.
pub(super) enum StagedPublicationKind {
    /// One named metric on a transitive chain.
    Metric,
    /// One named span on an authored diamond.
    Span,
    /// One named metric and span on a shared authored diamond.
    Paired,
}

/// Load only explicitly provided, independently obtained artifacts. The
/// shared CUE contract owns all selection, provenance, and publication shape.
pub(super) fn staged_publication_snapshot(
    request: &Path,
    kind: StagedPublicationKind,
    package_projections: &[(&str, &str)],
) -> Result<CueRegistry, DiagnosticMessages> {
    if !fs::symlink_metadata(request).map_err(cue_error)?.is_file() {
        return Err(cue_error(
            "expected a regular staged publication request without symlinks",
        ));
    }
    let authored: StagedPublicationRequest =
        serde_json::from_slice(&fs::read(request).map_err(cue_error)?).map_err(cue_error)?;
    let (count, manifest_name, model_name) = match kind {
        StagedPublicationKind::Metric => (2, "stagedRootManifest", "stagedRootDefinition"),
        StagedPublicationKind::Span => (4, "stagedSpanRootManifest", "stagedSpanRootDefinition"),
        StagedPublicationKind::Paired => (4, "stagedPairRootManifest", "stagedPairRootDefinition"),
    };
    if authored.providers.len() != count {
        return Err(cue_error(format!(
            "expected providers to be an array of length {count}"
        )));
    }
    let base = request.parent().unwrap_or_else(|| Path::new("."));
    let stage = tempfile::tempdir().map_err(cue_error)?;
    let mut artifacts = Artifacts::new(base, stage.path());
    artifacts.load(&authored.root_manifest, manifest_name)?;
    artifacts.load(&authored.root_definition, model_name)?;
    artifacts.load_providers(&authored.providers, "")?;

    match kind {
        StagedPublicationKind::Metric => {
            let mut projections = STAGED_CONTRACTS.to_vec();
            projections.extend_from_slice(package_projections);
            projections.push((
                "staged_metric_package.cue",
                include_str!("../../cue-native/staged-metric-package.cue"),
            ));
            let snapshot = CueRegistry::snapshot(&artifacts.inputs, None, &projections)?;
            // Force authored validation and graph safeguards that ordinary
            // package projection cannot observe.
            let _: serde_json::Value = snapshot.export("stagedMetricPublicationChecks")?;
            Ok(snapshot)
        }
        kind @ (StagedPublicationKind::Span | StagedPublicationKind::Paired) => {
            let (projection, expression) = match kind {
                StagedPublicationKind::Span => (
                    include_str!("../../cue-native/staged-span-package.cue"),
                    "stagedSpanPublicationSeed",
                ),
                StagedPublicationKind::Paired => (
                    include_str!("../../cue-native/staged-paired-package.cue"),
                    "stagedPairPublicationSeed",
                ),
                StagedPublicationKind::Metric => unreachable!("metric has a separate proof"),
            };
            artifacts.attach_contracts(
                std::iter::once(REGISTRY_CONTRACT)
                    .chain(STAGED_CONTRACTS)
                    .chain([
                        (
                            "staged_span_owner.cue",
                            include_str!("../../cue-native/staged-span-owner.cue"),
                        ),
                        ("staged_diamond_package.cue", projection),
                    ]),
            )?;
            // Prove complete authoring and acquire the typed handoff in one
            // export. Preserve exact JSON numbers across the host boundary.
            let seed = artifacts.run(
                Command::new("cue")
                    .args(["export", "-e", expression, "--out", "json"])
                    .args(&artifacts.inputs),
                "could not verify staged diamond publication",
            )?;
            let seed = String::from_utf8(seed).map_err(cue_error)?;
            let canonical = format!(
                "package registry\n_stagedSpanChecked: {seed}\npublication: _stagedSpanChecked.publication\n_verifiedStagedSpanImport: _stagedSpanChecked.verified\n"
            );
            let mut projections = package_projections.to_vec();
            projections.push(("verified_diamond_seed.cue", &canonical));
            CueRegistry::snapshot(&[], None, &projections)
        }
    }
}

struct Artifacts<'a> {
    base: &'a Path,
    stage: &'a Path,
    seen: BTreeSet<PathBuf>,
    inputs: Vec<PathBuf>,
}

impl<'a> Artifacts<'a> {
    fn new(base: &'a Path, stage: &'a Path) -> Self {
        Self {
            base,
            stage,
            seen: BTreeSet::new(),
            inputs: Vec::new(),
        }
    }

    fn attach_contracts(
        &mut self,
        contracts: impl IntoIterator<Item = (&'static str, &'static str)>,
    ) -> Result<(), DiagnosticMessages> {
        for (file, source) in contracts {
            let path = self.stage.join(file);
            fs::write(&path, source).map_err(cue_error)?;
            self.inputs.push(path);
        }
        Ok(())
    }

    fn load_providers(
        &mut self,
        providers: &[Provider],
        symbols: &str,
    ) -> Result<(), DiagnosticMessages> {
        let mut rows = String::new();
        for (i, provider) in providers.iter().enumerate() {
            self.load(&provider.manifest, &format!("manifest{i}"))?;
            self.load(&provider.wire, &format!("wire{i}"))?;
            rows.push_str(&format!("{{manifest: _manifest{i}, wire: _wire{i}}},\n"));
        }
        let input = self.stage.join("request.cue");
        fs::write(
            &input,
            format!("package registry\n_cliProviders: [{rows}]\n{symbols}\n"),
        )
        .map_err(cue_error)?;
        self.inputs.push(input);
        Ok(())
    }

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
