// SPDX-License-Identifier: Apache-2.0

//! Read package artifacts for the bounded staged dependency CUE projection.

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io::{self, Write};
use std::path::{Component, Path, PathBuf};
use std::process::Command;

use clap::Args;
use serde::Deserialize;
use sha2::{Digest, Sha256};
use weaver_common::diagnostic::{DiagnosticMessage, DiagnosticMessages};

use crate::registry::cue::{
    cue_error, import_yaml_documents, reject_ambiguous_cue_yaml_numbers, strict_yaml_preflight,
    CueRegistry,
};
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
    let event_count = request
        .symbols
        .iter()
        .filter(|item| item.kind == "event")
        .count();
    if event_count > 0 {
        // Bound snapshot evaluation work, not any topology shape.
        if event_count.saturating_mul(request.providers.len()) > 64 {
            return Err(cue_error(
                "staged event carrier proof exceeds 64 package-symbol cells",
            ));
        }
        artifacts.exact_digests = Some(BTreeMap::new());
    }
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
    if event_count > 0 {
        artifacts.verify_event_carriers(&bytes, request.providers.len(), event_count)?;
    }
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
    resolved_registry_uri: &str,
) -> Result<(CueRegistry, DiagnosticMessages), DiagnosticMessages> {
    let authored = read_staged_publication_request(request)?;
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
    if !relay_selectors && authored.providers.len() != count {
        return Err(cue_error(format!(
            "expected providers to be an array of length {count}"
        )));
    }
    let base = request.parent().unwrap_or_else(|| Path::new("."));
    let stage = tempfile::tempdir().map_err(cue_error)?;
    let mut artifacts = Artifacts::new(base, stage.path());
    artifacts.load(&authored.root_manifest, &format!("{root_label}Manifest"))?;
    let source = artifacts.load_decoded(
        &authored.root_definition,
        &format!("{root_label}Definition"),
    )?;
    // Presence commits this request to the closed group grammar, even
    // when the field is malformed. Never retry another publication lane.
    let direct_group = relay_selectors
        && source
            .get("imports")
            .and_then(|imports| imports.get("attribute_groups"))
            .is_some();
    if direct_group {
        if policy.is_some() {
            return Err(cue_error("staged public group requires policy skipping"));
        }
        if !(1..=16).contains(&authored.providers.len()) {
            return Err(cue_error(
                "staged public group accepts 1 to 16 exact artifact pairs",
            ));
        }
    } else if relay_selectors && !matches!(authored.providers.len(), 2 | 5) {
        return Err(cue_error(
            "expected providers to be an array of length 2 or 5",
        ));
    }
    artifacts.load_providers(&authored.providers, "")?;
    if direct_group {
        return staged_public_group_snapshot(&mut artifacts, resolved_registry_uri);
    }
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
    let uri = super::package::publication_uri(resolved_registry_uri)?;
    let projections = [
        super::package::PACKAGE_PROJECTION,
        ("publication_uri.cue", &uri),
        ("verified_staged_seed.cue", &canonical),
    ];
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

pub(super) const AUTHORED_V2_SOURCE: (&str, &str) = (
    "import_v2.cue",
    include_str!("../../cue-native/import-v2.cue"),
);

/// Process-private capability. Only this module can construct it, after
/// verified import of the exact independently supplied artifact bytes.
pub(super) struct VerifiedPublicGroupSeed(String);

impl VerifiedPublicGroupSeed {
    pub(super) fn as_json(&self) -> &str {
        &self.0
    }
}

fn staged_public_group_snapshot(
    artifacts: &mut Artifacts<'_>,
    resolved_registry_uri: &str,
) -> Result<(CueRegistry, DiagnosticMessages), DiagnosticMessages> {
    artifacts.attach_contracts(
        std::iter::once(REGISTRY_CONTRACT)
            .chain(STAGED_CONTRACTS)
            .chain([
                AUTHORED_V2_SOURCE,
                (
                    "staged_public_group_offer.cue",
                    include_str!("../../cue-native/staged-public-group-offer.cue"),
                ),
                (
                    "staged_authored_direct_group.cue",
                    include_str!("../../cue-native/staged-authored-direct-group.cue"),
                ),
                (
                    "staged_public_group_host.cue",
                    include_str!("../../cue-native/staged-public-group-host.cue"),
                ),
            ]),
    )?;
    verified_public_group_snapshot(
        artifacts,
        "stagedAuthoredDirectGroupSeed",
        "could not verify authored staged public group",
        resolved_registry_uri,
    )
}

fn read_staged_publication_request(
    request: &Path,
) -> Result<StagedPublicationRequest, DiagnosticMessages> {
    if !fs::symlink_metadata(request).map_err(cue_error)?.is_file() {
        return Err(cue_error(
            "expected a regular staged publication request without symlinks",
        ));
    }
    serde_json::from_slice(&fs::read(request).map_err(cue_error)?).map_err(cue_error)
}

/// Explicitly load an authored re-export from two local artifact pairs.
/// This route cannot select the direct group grammar or accept a caller seed.
pub(super) fn staged_public_group_reexport_request(
    request: &Path,
    resolved_registry_uri: &str,
) -> Result<(CueRegistry, DiagnosticMessages), DiagnosticMessages> {
    let authored = read_staged_publication_request(request)?;
    if authored.providers.len() != 2 {
        return Err(cue_error(
            "staged group re-export requires exactly two artifact pairs",
        ));
    }
    let base = request.parent().unwrap_or_else(|| Path::new("."));
    let stage = tempfile::tempdir().map_err(cue_error)?;
    let mut artifacts = Artifacts::new(base, stage.path());
    artifacts.load(&authored.root_manifest, "stagedSelectorsManifest")?;
    artifacts.load(&authored.root_definition, "stagedSelectorsDefinition")?;
    artifacts.load_providers(&authored.providers, "")?;
    staged_public_group_reexport_snapshot(&mut artifacts, resolved_registry_uri)
}

fn staged_public_group_reexport_snapshot(
    artifacts: &mut Artifacts<'_>,
    resolved_registry_uri: &str,
) -> Result<(CueRegistry, DiagnosticMessages), DiagnosticMessages> {
    artifacts.attach_contracts(
        std::iter::once(REGISTRY_CONTRACT)
            .chain(STAGED_CONTRACTS)
            .chain([
                AUTHORED_V2_SOURCE,
                (
                    "staged_public_group_offer.cue",
                    include_str!("../../cue-native/staged-public-group-offer.cue"),
                ),
                (
                    "staged_authored_direct_group.cue",
                    include_str!("../../cue-native/staged-authored-direct-group.cue"),
                ),
                (
                    "staged_public_group_reexport.cue",
                    include_str!("../../cue-native/staged-public-group-reexport.cue"),
                ),
                (
                    "staged_public_group_reexport_host.cue",
                    include_str!("../../cue-native/staged-public-group-reexport-host.cue"),
                ),
            ]),
    )?;
    verified_public_group_snapshot(
        artifacts,
        "stagedAuthoredReexportGroupSeed",
        "could not verify authored staged public group re-export",
        resolved_registry_uri,
    )
}

fn verified_public_group_snapshot(
    artifacts: &Artifacts<'_>,
    expression: &'static str,
    verification_error: &'static str,
    resolved_registry_uri: &str,
) -> Result<(CueRegistry, DiagnosticMessages), DiagnosticMessages> {
    let seed = artifacts.run(
        Command::new("cue")
            .args(["export", "-e", expression, "--out", "json"])
            .args(&artifacts.inputs),
        verification_error,
    )?;
    let verified = VerifiedPublicGroupSeed(String::from_utf8(seed).map_err(cue_error)?);
    let snapshot =
        CueRegistry::snapshot_verified_staged_public_group(&verified, resolved_registry_uri)?;
    Ok((snapshot, DiagnosticMessages::empty()))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct StagedPolicyData {
    #[serde(rename = "packagePolicy")]
    _package_policy: BTreeMap<String, serde::de::IgnoredAny>,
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
    exact_digests: Option<BTreeMap<String, String>>,
    inputs: Vec<PathBuf>,
}

impl<'a> Artifacts<'a> {
    fn new(base: &'a Path, stage: &'a Path) -> Self {
        Self {
            base,
            stage,
            seen: BTreeSet::new(),
            exact_digests: None,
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
        self.load_decoded(requested, name).map(|_| ())
    }

    fn load_decoded(
        &mut self,
        requested: &Path,
        name: &str,
    ) -> Result<serde_json::Value, DiagnosticMessages> {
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
        let decoded = strict_yaml_preflight(&bytes)
            .map_err(|err| cue_error(format!("invalid YAML artifact {}: {err}", path.display())))?;
        reject_ambiguous_cue_yaml_numbers(&bytes)
            .map_err(|err| cue_error(format!("invalid YAML artifact {}: {err}", path.display())))?;
        if let Some(digests) = &mut self.exact_digests {
            let _ = digests.insert(name.to_owned(), format!("{:x}", Sha256::digest(&bytes)));
        }
        let source = self.stage.join(format!("{name}.yaml"));
        let output = self.stage.join(format!("{name}.cue"));
        fs::write(&source, bytes).map_err(cue_error)?;
        let _ = self.run(
            &mut import_yaml_documents(&source, &output, &[&format!("_{name}")]),
            &format!("could not import {}", path.display()),
        )?;
        self.inputs.push(output);
        Ok(decoded)
    }

    /// Complete carrier evidence for event reports, before stdout is touched.
    /// Each exact input is frozen by load(); the report and seed numbers
    /// are carried as raw CUE/JSON, never reserialized by Rust.
    fn verify_event_carriers(
        &mut self,
        report: &[u8],
        provider_count: usize,
        event_count: usize,
    ) -> Result<(), DiagnosticMessages> {
        #[derive(Deserialize)]
        struct CarrierHandoff {
            seed_json: String,
        }

        let digests = self
            .exact_digests
            .as_ref()
            .ok_or_else(|| cue_error("missing frozen carrier digests"))?;
        let digest = |name: &str| {
            digests
                .get(name)
                .ok_or_else(|| cue_error("missing digest for frozen carrier artifact"))
        };
        let mut pairs = Vec::with_capacity(provider_count);
        for i in 0..provider_count {
            pairs.push(serde_json::json!({
                "manifest_sha256": digest(&format!("manifest{i}"))?,
                "wire_sha256": digest(&format!("wire{i}"))?,
            }));
        }
        let digest_root = serde_json::to_string(digest("rootManifest")?).map_err(cue_error)?;
        let pairs = serde_json::to_string(&pairs).map_err(cue_error)?;
        let report = std::str::from_utf8(report).map_err(cue_error)?;
        let handoff = self.stage.join("event_carrier_handoff.cue");
        fs::write(
            &handoff,
            format!("package registry\n_confirmedDependencyReport: {report}\n_rootCarrierDigest: {digest_root}\n_carrierPairDigests: {pairs}\n"),
        )
        .map_err(cue_error)?;
        self.attach_contracts([
            (
                "staged_carrier_batch.cue",
                include_str!("../../cue-native/staged-carrier-batch.cue"),
            ),
            (
                "staged_carrier_boundary.cue",
                include_str!("../../cue-native/staged-carrier-boundary.cue"),
            ),
            (
                "staged_exact_offer_witness.cue",
                include_str!("../../cue-native/staged-exact-offer-witness.cue"),
            ),
        ])?;
        let seed = self.run(
            Command::new("cue")
                .args(["export", "-e", "stagedEventCarrierSeeds", "--out", "json"])
                .args(&self.inputs)
                .arg(handoff),
            "could not snapshot complete staged event carriers",
        )?;
        let handoffs: Vec<CarrierHandoff> = serde_json::from_slice(&seed).map_err(cue_error)?;
        if handoffs.len() != event_count {
            return Err(cue_error(
                "staged carrier proof count differs from requested events",
            ));
        }

        // Open a new evaluator on each concrete event seed. The batch
        // provenance checks have already run. Freezing the seed avoids lazy
        // cross-stage structural cycles for valid inputs.
        let proof_path = self.stage.join("event_carrier_proof.cue");
        for handoff in handoffs {
            fs::write(
                &proof_path,
                format!(
                    "package registry\nconfirmed: #ProveStagedOffer & {}\n",
                    handoff.seed_json
                ),
            )
            .map_err(cue_error)?;
            let _proof = self.run(
                Command::new("cue")
                    .args(["export", "-e", "confirmed", "--out", "json"])
                    .arg(self.stage.join("registry.cue"))
                    .arg(self.stage.join("staged_dependency_graph.cue"))
                    .arg(self.stage.join("staged_dependency_payload.cue"))
                    .arg(self.stage.join("staged_exact_offer_witness.cue"))
                    .arg(&proof_path),
                "could not prove complete staged event carrier routes",
            )?;
        }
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

#[cfg(test)]
mod reexport_tests {
    use super::*;

    #[test]
    fn ambiguous_artifact_stops_before_staging_and_pin_record() {
        let base = tempfile::tempdir().expect("artifact directory");
        let stage = tempfile::tempdir().expect("staging directory");
        let wire = b"attribute_catalog: [{examples: [-0123]}]\n";
        fs::write(base.path().join("resolved.yaml"), wire).expect("artifact bytes");
        let mut artifacts = Artifacts::new(base.path(), stage.path());
        artifacts.exact_digests = Some(BTreeMap::new());

        let diagnostics = artifacts
            .load(Path::new("resolved.yaml"), "wire0")
            .expect_err("ambiguous scalar must not reach CUE import");
        let diagnostics = serde_json::to_string(&diagnostics).expect("serialize diagnostics");
        assert!(diagnostics.contains("invalid YAML artifact"));
        assert!(diagnostics.contains("ambiguous leading-zero YAML integer"));
        assert!(artifacts.inputs.is_empty());
        assert!(
            artifacts
                .exact_digests
                .as_ref()
                .is_some_and(BTreeMap::is_empty)
        );
        assert!(fs::read_dir(stage.path()).unwrap().next().is_none());
        assert_eq!(fs::read(base.path().join("resolved.yaml")).unwrap(), wire);
    }

    /// Run with pinned stock v0.29.0 in WEAVER and CUE v0.18.0 on PATH.
    /// Ordinary cargo test runs do not load CUE or stock Weaver.
    #[test]
    #[ignore = "requires the pinned Weaver and CUE differential executables"]
    fn private_reexport_snapshot_matches_stock() {
        let temp = tempfile::tempdir().expect("temporary differential fixture");
        let fixture = temp.path().join("fixture");
        let root = std::env::var_os("CARGO_MANIFEST_DIR")
            .unwrap_or_else(|| env!("CARGO_MANIFEST_DIR").into());
        let script = Path::new(&root).join("cue-native/test-stock-public-group-reexport.sh");
        let run = Command::new("sh")
            .arg(script)
            .env("CUE", "cue")
            .env("WEAVER_REEXPORT_TEST_FIXTURE", &fixture)
            .output()
            .expect("run pinned stock differential");
        assert!(
            run.status.success(),
            "stock differential failed: {}",
            String::from_utf8_lossy(&run.stderr)
        );

        fn snapshot(
            fixture: &Path,
            root: &str,
            provider: &str,
        ) -> Result<(CueRegistry, DiagnosticMessages), DiagnosticMessages> {
            let temp = tempfile::tempdir().map_err(cue_error)?;
            let mut artifacts = Artifacts::new(fixture, temp.path());
            artifacts.load(Path::new(root), "stagedSelectorsManifest")?;
            artifacts.load(Path::new("model.yaml"), "stagedSelectorsDefinition")?;
            let pair = |name: &str| Provider {
                manifest: Path::new(name).join("manifest.yaml"),
                wire: Path::new(name).join("resolved.yaml"),
            };
            artifacts.load_providers(&[pair("leaf"), pair(provider)], "")?;
            staged_public_group_reexport_snapshot(&mut artifacts, "resolved.yaml")
        }

        let (registry, diagnostics) = snapshot(&fixture, "root-authored.yaml", "carrier")
            .expect("trusted re-export snapshot");
        assert!(diagnostics.is_empty());
        assert!(registry
            .validate()
            .expect("valid canonical package")
            .is_none());
        let wire: BTreeMap<String, String> = registry
            .export("publicationWire")
            .expect("ordinary canonical wire writer");
        for kind in ["manifest", "resolved"] {
            let expected =
                fs::read_to_string(fixture.join("expected").join(format!("{kind}.yaml")))
                    .expect("read actual stock wire");
            let decode = |yaml: &str| -> serde_json::Value {
                serde_saphyr::from_str(yaml).expect("decode published YAML")
            };
            assert_eq!(decode(&wire[kind]), decode(&expected), "{kind}");
        }
        match snapshot(&fixture, "root-silent.yaml", "silent") {
            Ok(_) => panic!("an exact carrier without an offer must not mint a snapshot"),
            Err(error) => {
                assert!(error.has_error());
                assert!(
                    serde_json::to_string(&error)
                        .expect("serialize diagnostics")
                        .contains("one eligible exact re-export offer"),
                    "{error:?}",
                );
            }
        }
    }
}
