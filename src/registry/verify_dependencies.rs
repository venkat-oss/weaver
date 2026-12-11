// SPDX-License-Identifier: Apache-2.0

//! Read package artifacts for the bounded staged dependency CUE projection.

use std::collections::BTreeSet;
use std::fs;
use std::io::{self, Write};
use std::path::{Component, Path, PathBuf};
use std::process::Command;

use clap::Args;
use serde::Deserialize;
use weaver_common::diagnostic::{DiagnosticMessage, DiagnosticMessages};

use crate::registry::cue::{cue_error, import_yaml_documents, strict_yaml_preflight, CueRegistry};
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
    /// Exact or bounded trailing-wildcard imports from direct or relayed leaves.
    BaseSelectors,
}

#[derive(Deserialize)]
struct StagedPublicationFindings {
    // Read only diagnostics. The original seed bytes, not a reserialized
    // representation of the payload, are handed to the canonical publisher.
    #[serde(default)]
    warnings: Vec<StagedPublicationWarning>,
}

#[derive(Deserialize)]
enum StagedPublicationWarning {
    UnmatchedImport { pattern: String, signal: String },
}

/// Load only explicitly provided, independently obtained artifacts. The
/// shared CUE contract owns all selection, provenance, and publication shape.
pub(super) fn staged_publication_snapshot(
    request: &Path,
    kind: StagedPublicationKind,
    policy: Option<&Path>,
    package_projections: &[(&str, &str)],
) -> Result<(CueRegistry, DiagnosticMessages), DiagnosticMessages> {
    if !fs::symlink_metadata(request).map_err(cue_error)?.is_file() {
        return Err(cue_error(
            "expected a regular staged publication request without symlinks",
        ));
    }
    let authored: StagedPublicationRequest =
        serde_json::from_slice(&fs::read(request).map_err(cue_error)?).map_err(cue_error)?;
    let (count, root_label, projection) = match kind {
        StagedPublicationKind::Metric => (
            2,
            "stagedRoot",
            include_str!("../../cue-native/staged-metric-package.cue"),
        ),
        StagedPublicationKind::Span => (
            4,
            "stagedSpanRoot",
            include_str!("../../cue-native/staged-span-package.cue"),
        ),
        StagedPublicationKind::Paired => (
            4,
            "stagedPairRoot",
            include_str!("../../cue-native/staged-paired-package.cue"),
        ),
        StagedPublicationKind::BaseSelectors => (
            2,
            "stagedSelectors",
            include_str!("../../cue-native/staged-base-selectors.cue"),
        ),
    };
    let relay_selectors = matches!(kind, StagedPublicationKind::BaseSelectors);
    if relay_selectors && !matches!(authored.providers.len(), 2 | 5) {
        return Err(cue_error(
            "expected providers to be an array of length 2 or 5",
        ));
    }
    if !relay_selectors && authored.providers.len() != count {
        return Err(cue_error(format!(
            "expected providers to be an array of length {count}"
        )));
    }
    let base = request.parent().unwrap_or_else(|| Path::new("."));
    let stage = tempfile::tempdir().map_err(cue_error)?;
    let mut artifacts = Artifacts::new(base, stage.path());
    artifacts.load(&authored.root_manifest, &format!("{root_label}Manifest"))?;
    artifacts.load(
        &authored.root_definition,
        &format!("{root_label}Definition"),
    )?;
    artifacts.load_providers(&authored.providers, "")?;
    let needs_span_owner = matches!(
        kind,
        StagedPublicationKind::Span | StagedPublicationKind::Paired
    );
    artifacts.attach_contracts(
        std::iter::once(REGISTRY_CONTRACT)
            .chain(STAGED_CONTRACTS)
            .chain(needs_span_owner.then_some((
                "staged_span_owner.cue",
                include_str!("../../cue-native/staged-span-owner.cue"),
            )))
            .chain([("staged_publication.cue", projection)]),
    )?;
    // Validate the authored scope and acquire its typed handoff together.
    // Keep the exact JSON rather than round-tripping numeric values in Rust.
    let seed = artifacts.run(
        Command::new("cue")
            .args(["export", "-e", "stagedPublicationSeed", "--out", "json"])
            .args(&artifacts.inputs),
        match kind {
            StagedPublicationKind::Metric => "could not verify staged metric publication",
            StagedPublicationKind::Span | StagedPublicationKind::Paired => {
                "could not verify staged diamond publication"
            }
            StagedPublicationKind::BaseSelectors => "could not verify staged base selectors",
        },
    )?;
    let seed = String::from_utf8(seed).map_err(cue_error)?;
    let findings: StagedPublicationFindings = serde_json::from_str(&seed).map_err(cue_error)?;
    let warnings = DiagnosticMessages::new(
        findings
            .warnings
            .into_iter()
            .map(|warning| match warning {
                StagedPublicationWarning::UnmatchedImport { pattern, signal } => {
                    DiagnosticMessage::new(weaver_resolver::Error::UnmatchedImport {
                        pattern,
                        signal,
                    })
                }
            })
            .collect(),
    );
    let canonical_fields = match kind {
        StagedPublicationKind::Metric => {
            "registry: metric_import: _stagedPublication.verified.metric_import\n\
             dependencyInputs: metricProvider: _stagedPublication.verified.metric_provider"
        }
        StagedPublicationKind::Span | StagedPublicationKind::Paired => {
            "_verifiedStagedSpanImport: _stagedPublication.verified"
        }
        StagedPublicationKind::BaseSelectors => {
            "_verifiedStagedBaseSelectors: _stagedPublication.verified"
        }
    };
    let canonical = format!(
        "package registry\n_stagedPublication: {seed}\npublication: _stagedPublication.publication\n{canonical_fields}\n"
    );
    let mut projections = package_projections.to_vec();
    projections.push(("verified_staged_seed.cue", &canonical));
    let snapshot = if let Some(path) = policy {
        let policy_data = staged_policy_data(&artifacts, path)?;
        let mut snapshot = CueRegistry::snapshot_offline(&[], Some(&policy_data), &projections)?;
        snapshot.set_policy_provenance(path.to_path_buf());
        snapshot
    } else {
        CueRegistry::snapshot(&[], None, &projections)?
    };
    Ok((snapshot, warnings))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct StagedPolicyData {
    #[serde(rename = "packagePolicy")]
    _package_policy: std::collections::BTreeMap<String, serde::de::IgnoredAny>,
}

fn staged_policy_data(
    artifacts: &Artifacts<'_>,
    policy: &Path,
) -> Result<PathBuf, DiagnosticMessages> {
    let meta = fs::symlink_metadata(policy).map_err(cue_error)?;
    if policy.extension().is_none_or(|ext| ext != "cue") || !meta.is_file() {
        return Err(cue_error(
            "expected a regular staged CUE policy file without symlinks",
        ));
    }
    let source_path = artifacts.stage.join("standalone_policy.cue");
    let _ = fs::copy(policy, &source_path).map_err(cue_error)?;
    // Evaluate this file by itself, offline. Apart from the data under
    // packagePolicy, its expressions and declarations must never unify with
    // the staged seed or its publication projection.
    let bytes = artifacts.run(
        Command::new("cue")
            .args(["export", "--out", "json"])
            .arg(source_path),
        "could not evaluate standalone staged CUE policy",
    )?;
    let _: StagedPolicyData = serde_json::from_slice(&bytes).map_err(|err| {
        cue_error(format!(
            "expected only the packagePolicy object in staged CUE policy: {err}"
        ))
    })?;
    let policy_data = String::from_utf8(bytes).map_err(cue_error)?;
    let output = artifacts.stage.join("staged_policy_data.cue");
    fs::write(&output, format!("package registry\n{policy_data}")).map_err(cue_error)?;
    Ok(output)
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
        let _ = strict_yaml_preflight(&bytes)
            .map_err(|err| cue_error(format!("invalid YAML artifact {}: {err}", path.display())))?;
        let source = self.stage.join(format!("{name}.yaml"));
        let output = self.stage.join(format!("{name}.cue"));
        fs::write(&source, bytes).map_err(cue_error)?;
        let _ = self.run(
            &mut import_yaml_documents(&source, &output, &[&format!("_{name}")]),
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
