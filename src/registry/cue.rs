// SPDX-License-Identifier: Apache-2.0

//! Snapshot CUE registry inputs before applying a command-specific projection.

use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

use globset::{Glob, GlobSetBuilder};
use serde::{de::DeserializeOwned, Deserialize, Serialize};
use weaver_checker::{FindingMatcher, FindingModifier, NameMatcher, PolicyFinding};
use weaver_common::diagnostic::{DiagnosticMessage, DiagnosticMessages};
use weaver_config::{EffectivePolicyConfig, WeaverConfig};
use weaver_forge::v2::registry::ForgeResolvedRegistry;
use weaver_resolved_schema::v2::ResolvedTelemetrySchema;
use weaver_resolver::NullSchemaResolver;
use weaver_semconv::schema_url::SchemaUrl;

use crate::registry::{Error, PolicyArgs, RegistryArgs};

mod executable;
mod yaml_scalar_guard;
pub(super) use executable::CueExecutable;
pub(super) use yaml_scalar_guard::reject_ambiguous_cue_yaml_numbers;

pub(crate) fn cue_error(error: impl std::fmt::Display) -> DiagnosticMessages {
    Error::Config {
        error: format!("CUE registry: {error}"),
    }
    .into()
}

/// Check the original YAML for ambiguities CUE unification could hide.
pub(super) fn strict_yaml_preflight(
    bytes: &[u8],
) -> Result<serde_json::Value, serde_saphyr::Error> {
    let mut options = serde_saphyr::Options::default();
    options.duplicate_keys = serde_saphyr::DuplicateKeyPolicy::Error;
    options.merge_keys = serde_saphyr::MergeKeyPolicy::Error;
    options.reject_unsupported_tags = true;
    serde_saphyr::from_slice_with_options(bytes, options)
}

/// Read the unchanged YAML snapshot as CUE data, preserving document boundaries.
pub(super) fn import_yaml_documents(source: &Path, output: &Path, labels: &[&str]) -> Command {
    import_yaml_documents_with(&CueExecutable::Ambient, source, output, labels)
}

pub(super) fn import_yaml_documents_with(
    executable: &CueExecutable,
    source: &Path,
    output: &Path,
    labels: &[&str],
) -> Command {
    let mut command = executable.command("import");
    let _ = command.args(["-p", "registry", "--list"]);
    for label in labels {
        let _ = command.args(["-l", &format!("{label}:")]);
    }
    let _ = command.arg("yaml:").arg(source).arg("-o").arg(output);
    command
}

#[derive(Deserialize)]
struct SelectorInput {
    patterns: Vec<String>,
    names: Vec<String>,
}

#[derive(Deserialize)]
struct DependencySelectorInput {
    metrics: SelectorInput,
    events: SelectorInput,
}

#[derive(Deserialize)]
struct UnmatchedDependencySelectors {
    metrics: Vec<String>,
    events: Vec<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct PolicyPreflight {
    glob_input: PolicyNameGlobInput,
    required_baseline_rules: Vec<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct PolicyNameGlobInput {
    names: Vec<String>,
    rules: Vec<PolicyNameGlobRule>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct PolicyNameGlobRule {
    index: String,
    patterns: Vec<String>,
}

#[derive(Serialize)]
struct PolicyNameGlobProof {
    patterns: Vec<String>,
    names: Vec<String>,
}

#[derive(Clone, Copy)]
enum SelectorHandling {
    MatchFromSnapshot,
    NoPatternsInSnapshot,
    DisallowedByClosedDirectory,
}

// Ordinary CUE files can author same-package fields; absence of a
// trusted host capability must always hard-bind the group proof to [].
enum PublicGroupProof<'a> {
    NotAdmitted,
    Verified(&'a super::verify_dependencies::VerifiedPublicGroupSeed),
}

pub(crate) struct CueRegistry {
    staging: tempfile::TempDir,
    paths: Vec<PathBuf>,
    policy: Option<PathBuf>,
    finding_modifier: Option<FindingModifier>,
    required_policy_baseline_rule: Option<String>,
    policy_baseline_attached: bool,
    offline: bool,
    selectors: SelectorHandling,
    executable: CueExecutable,
}

impl CueRegistry {
    pub(crate) fn snapshot(
        files: &[PathBuf],
        policy: Option<&Path>,
        projections: &[(&str, &str)],
    ) -> Result<Self, DiagnosticMessages> {
        Self::snapshot_with_registry(
            files,
            policy,
            projections,
            false,
            SelectorHandling::MatchFromSnapshot,
            PublicGroupProof::NotAdmitted,
            CueExecutable::Ambient,
        )
    }

    /// Snapshot and evaluate standalone inputs without a CUE module registry.
    pub(crate) fn snapshot_offline(
        files: &[PathBuf],
        policy: Option<&Path>,
        projections: &[(&str, &str)],
    ) -> Result<Self, DiagnosticMessages> {
        Self::snapshot_with_registry(
            files,
            policy,
            projections,
            true,
            SelectorHandling::MatchFromSnapshot,
            PublicGroupProof::NotAdmitted,
            CueExecutable::Ambient,
        )
    }

    /// Called only after the Markdown directory loader freezes the closed
    /// V2 definition stream and rejects any user-supplied CUE policy. Its
    /// directory manifest permits only an empty dependency array.
    pub(super) fn snapshot_closed_markdown_directory(
        files: &[PathBuf],
        directory_contract: &[(&str, &str)],
    ) -> Result<Self, DiagnosticMessages> {
        Self::snapshot_with_registry(
            files,
            None,
            directory_contract,
            false,
            SelectorHandling::DisallowedByClosedDirectory,
            PublicGroupProof::NotAdmitted,
            CueExecutable::Ambient,
        )
    }

    /// The staged verifier constructed the only admissible group proof.
    /// No user files, policies, or caller-selected CUE projections enter
    /// this snapshot; the URI is encoded as data by the normal publisher.
    pub(super) fn snapshot_verified_staged_public_group(
        seed: &super::verify_dependencies::VerifiedPublicGroupSeed,
        resolved_registry_uri: &str,
    ) -> Result<Self, DiagnosticMessages> {
        let uri = super::package::publication_uri(resolved_registry_uri)?;
        Self::snapshot_with_registry(
            &[],
            None,
            &[
                super::verify_dependencies::AUTHORED_V2_SOURCE,
                super::package::PACKAGE_PROJECTION,
                ("publication_uri.cue", &uri),
            ],
            true,
            SelectorHandling::NoPatternsInSnapshot,
            PublicGroupProof::Verified(seed),
            CueExecutable::Ambient,
        )
    }

    pub(super) fn snapshot_local_stats(
        files: &[PathBuf],
        projections: &[(&str, &str)],
        executable: &CueExecutable,
    ) -> Result<Self, DiagnosticMessages> {
        Self::snapshot_with_registry(
            files,
            None,
            projections,
            executable.is_bound(),
            SelectorHandling::MatchFromSnapshot,
            PublicGroupProof::NotAdmitted,
            executable.clone(),
        )
    }

    fn snapshot_with_registry(
        files: &[PathBuf],
        policy: Option<&Path>,
        projections: &[(&str, &str)],
        offline: bool,
        selectors: SelectorHandling,
        public_group_proof: PublicGroupProof<'_>,
        executable: CueExecutable,
    ) -> Result<Self, DiagnosticMessages> {
        let staging = tempfile::tempdir().map_err(cue_error)?;
        let host_seed = match public_group_proof {
            PublicGroupProof::NotAdmitted => None,
            PublicGroupProof::Verified(seed) => Some(format!(
                "package registry\n_verifiedGroupSeed: {}\npublication: _verifiedGroupSeed.publication\nsource: _verifiedGroupSeed.local_source\n_verifiedStagedPublicGroupImports: [_verifiedGroupSeed.verified]\n",
                seed.as_json()
            )),
        };
        let group_proof_contract = if let Some(source) = host_seed.as_deref() {
            ("verified_staged_group_seed.cue", source)
        } else {
            (
                "unavailable_group_proof.cue",
                "package registry\n_verifiedStagedPublicGroupImports: []\n",
            )
        };
        let mut contract = vec![
            (
                "registry.cue",
                include_str!("../../cue-native/registry.cue"),
            ),
            (
                "materialized.cue",
                include_str!("../../cue-native/materialized.cue"),
            ),
            group_proof_contract,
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
        let mut registry = Self {
            staging,
            paths,
            policy: policy.map(Path::to_path_buf),
            finding_modifier: None,
            required_policy_baseline_rule: None,
            policy_baseline_attached: false,
            offline,
            selectors,
            executable,
        };
        if matches!(selectors, SelectorHandling::MatchFromSnapshot) {
            registry.match_dependency_selectors()?;
        }
        if registry.policy.is_some() {
            registry.prepare_policy()?;
        }
        Ok(registry)
    }

    /// Add host-owned projections without re-reading the snapshotted inputs.
    pub(crate) fn attach_projections(
        &mut self,
        projections: &[(&str, &str)],
    ) -> Result<(), DiagnosticMessages> {
        for (name, source) in projections {
            let path = self.staging.path().join(name);
            if self.paths.contains(&path) {
                return Err(cue_error(format!("duplicate CUE projection: {name}")));
            }
            fs::write(&path, source).map_err(cue_error)?;
            self.paths.push(path);
        }
        Ok(())
    }

    fn match_dependency_selectors(&mut self) -> Result<(), DiagnosticMessages> {
        let DependencySelectorInput { metrics, events } = self.export("dependencySelectorInput")?;
        if metrics.patterns.is_empty() && events.patterns.is_empty() {
            // These lists came from the same frozen input that validation
            // will use. An empty pattern list cannot produce unmatched rows.
            self.selectors = SelectorHandling::NoPatternsInSnapshot;
            return Ok(());
        }

        let metrics =
            serde_json::to_string(&Self::match_selector_input(metrics)?).map_err(cue_error)?;
        let events =
            serde_json::to_string(&Self::match_selector_input(events)?).map_err(cue_error)?;
        let path = self.staging.path().join("selector_matches.cue");
        fs::write(
            &path,
            format!(
                "package registry\n_metricGlobMatches: {metrics}\n_eventGlobMatches: {events}\n"
            ),
        )
        .map_err(cue_error)?;
        self.paths.push(path);
        Ok(())
    }

    fn match_selector_input(input: SelectorInput) -> Result<Vec<Vec<String>>, DiagnosticMessages> {
        let SelectorInput { patterns, names } = input;
        let mut matches = vec![Vec::new(); patterns.len()];
        if patterns.is_empty() {
            return Ok(matches);
        }
        let mut builder = GlobSetBuilder::new();
        for pattern in &patterns {
            let _ = builder.add(Glob::new(pattern).map_err(cue_error)?);
        }
        let matcher = builder.build().map_err(cue_error)?;
        for name in &names {
            for index in matcher.matches(name) {
                matches[index].push(name.clone());
            }
        }
        Ok(matches)
    }

    fn prepare_policy(&mut self) -> Result<(), DiagnosticMessages> {
        let PolicyPreflight {
            glob_input: PolicyNameGlobInput { names, rules },
            required_baseline_rules,
        } = self.export("policyPreflight")?;
        self.required_policy_baseline_rule = required_baseline_rules.into_iter().next();
        if rules.is_empty() {
            return Ok(());
        }
        let mut proof = BTreeMap::new();
        for rule in rules {
            let matcher = NameMatcher::compile(&rule.patterns)
                .map_err(crate::weaver::Error::from)?
                .ok_or_else(|| cue_error("policy name glob patterns cannot be empty"))?;
            let matched = names
                .iter()
                .filter(|name| matcher.is_match(name))
                .cloned()
                .collect();
            let _ = proof.insert(
                rule.index,
                PolicyNameGlobProof {
                    patterns: rule.patterns,
                    names: matched,
                },
            );
        }
        let encoded = serde_json::to_string(&proof).map_err(cue_error)?;
        let path = self.staging.path().join("policy_glob_proof.cue");
        // Conflicting input constraints cannot override the closed, recomputed proof.
        fs::write(
            &path,
            format!("package registry\n_policyNameGlobProof: close({encoded})\n"),
        )
        .map_err(cue_error)?;
        self.paths.push(path);
        Ok(())
    }

    fn run(&self, args: &[&str]) -> Result<Vec<u8>, DiagnosticMessages> {
        let mut command = self.executable.command(args[0]);
        let _ = command.args(&args[1..]).args(&self.paths);
        if self.offline {
            let _ = command
                .current_dir(self.staging.path())
                .env("CUE_REGISTRY", "none")
                .env("CUE_CACHE_DIR", self.staging.path().join("cue-cache"));
        }
        let result = command.output().map_err(|error| {
            if self.executable.is_bound() {
                cue_error(format!("could not run pinned paired CUE: {error}"))
            } else {
                cue_error(format!("could not run cue on PATH: {error}"))
            }
        })?;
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

    pub(crate) fn attach_live_advice_keys(
        &mut self,
        keys: &BTreeMap<&str, bool>,
    ) -> Result<(), DiagnosticMessages> {
        let encoded = serde_json::to_string(keys).map_err(cue_error)?;
        let path = self.staging.path().join("live_advice_keys.cue");
        fs::write(
            &path,
            format!("package registry\n_liveAdviceAttributeKeys: close({encoded})\n"),
        )
        .map_err(cue_error)?;
        if !self.paths.contains(&path) {
            self.paths.push(path);
        }
        Ok(())
    }

    pub(crate) fn attach_metric_replay_observations(
        &mut self,
        names: &BTreeMap<&str, bool>,
        attribute_keys: &BTreeMap<&str, bool>,
    ) -> Result<(), DiagnosticMessages> {
        let names = serde_json::to_string(names).map_err(cue_error)?;
        let keys = serde_json::to_string(attribute_keys).map_err(cue_error)?;
        let path = self
            .staging
            .path()
            .join("live_metric_replay_observations.cue");
        fs::write(
            &path,
            format!(
                "package registry\n_liveMetricReplayNames: close({names})\n_liveMetricReplayAttributeKeys: close({keys})\n",
            ),
        )
        .map_err(cue_error)?;
        self.paths.push(path);
        Ok(())
    }

    pub(crate) fn attach_span_event_lookups(
        &mut self,
        spans: &[serde_json::Value],
        lookups: &BTreeMap<String, serde_json::Value>,
    ) -> Result<(), DiagnosticMessages> {
        let projection = self.staging.path().join("live_span_event_observations.cue");
        fs::write(
            &projection,
            include_str!("../../cue-native/live-span-event-observations.cue"),
        )
        .map_err(cue_error)?;
        self.paths.push(projection);
        let spans = serde_json::to_string(spans).map_err(cue_error)?;
        let lookups = serde_json::to_string(lookups).map_err(cue_error)?;
        let path = self.staging.path().join("span_event_lookups.cue");
        fs::write(
            &path,
            format!("package registry\n_replayKeySpans: {spans}\n_replayOccurrenceLookups: close({lookups})\n"),
        )
        .map_err(cue_error)?;
        self.paths.push(path);
        Ok(())
    }

    pub(crate) fn attach_policy_baseline(
        &mut self,
        baseline: &Self,
    ) -> Result<(), DiagnosticMessages> {
        let _ = baseline.validate()?;
        let facts: serde_json::Value = baseline.export("policyBaselineFacts")?;
        let encoded = serde_json::to_string(&facts).map_err(cue_error)?;
        let path = self.staging.path().join("policy_baseline.cue");
        fs::write(
            &path,
            format!("package registry\n_policyBaselineFacts: close({encoded})\n"),
        )
        .map_err(cue_error)?;
        self.paths.push(path);
        self.policy_baseline_attached = true;
        Ok(())
    }

    pub(super) fn set_policy_provenance(&mut self, path: PathBuf) {
        self.policy = Some(path);
    }

    pub(super) fn with_policy_finding_modifier(
        mut self,
        modifier: Option<FindingModifier>,
    ) -> Self {
        self.finding_modifier = modifier;
        self
    }

    pub(crate) fn validate(&self) -> Result<Option<DiagnosticMessages>, DiagnosticMessages> {
        if let (Some(rule), false) = (
            &self.required_policy_baseline_rule,
            self.policy_baseline_attached,
        ) {
            return Err(cue_error(format!(
                "{rule}_requires_CUE_baseline: supply --cue-baseline-file to registry check"
            )));
        }
        let _ = self.run(&["vet", "-c"])?;
        if let Some(policy) = &self.policy {
            let mut findings: Vec<PolicyFinding> = self.export("packageFindings")?;
            // Only successfully produced typed findings can be suppressed.
            // Baseline, model and policy evaluation errors return before this.
            if let Some(modifier) = &self.finding_modifier {
                findings = findings
                    .into_iter()
                    .filter_map(|finding| modifier.apply(finding))
                    .collect();
            }
            if !findings.is_empty() {
                return Err(policy_findings(findings, &policy.display().to_string()));
            }
        }
        if !matches!(self.selectors, SelectorHandling::MatchFromSnapshot) {
            return Ok(None);
        }
        let UnmatchedDependencySelectors { metrics, events } =
            self.export("unmatchedDependencySelectors")?;
        Ok((!metrics.is_empty() || !events.is_empty()).then(|| {
            DiagnosticMessages::new(
                [("metrics", metrics), ("events", events)]
                    .into_iter()
                    .flat_map(|(signal, patterns)| {
                        patterns.into_iter().map(move |pattern| {
                            DiagnosticMessage::new(weaver_resolver::Error::UnmatchedImport {
                                pattern,
                                signal: signal.to_owned(),
                            })
                        })
                    })
                    .collect(),
            )
        }))
    }
}

pub(super) fn policy_findings(
    findings: Vec<PolicyFinding>,
    provenance: &str,
) -> DiagnosticMessages {
    DiagnosticMessages::new(
        findings
            .into_iter()
            .map(|finding| {
                DiagnosticMessage::new(weaver_checker::Error::PolicyViolation {
                    provenance: provenance.to_owned(),
                    violation: Box::new(finding),
                })
            })
            .collect(),
    )
}

/// Check a scoped authored definition, without producing a canonical registry.
pub(crate) fn check_authored_enum(path: &Path) -> Result<(), DiagnosticMessages> {
    if !matches!(
        path.extension().and_then(|ext| ext.to_str()),
        Some("yaml" | "yml")
    ) || !fs::symlink_metadata(path).map_err(cue_error)?.is_file()
    {
        return Err(cue_error("expected one regular YAML definition file"));
    }
    let staging = tempfile::tempdir().map_err(cue_error)?;
    let source = staging.path().join("definition.yaml");
    let generated = staging.path().join("source_data.cue");
    let bytes = fs::read(path).map_err(cue_error)?;
    // CUE unification permits repeated identical fields. Do not let that
    // normalize duplicate YAML mapping keys before checking the original.
    let envelope = strict_yaml_preflight(&bytes).map_err(cue_error)?;
    // Select entire enum-only documents, not an enum subset of a document
    // whose other definitions we cannot qualify in this mode. CUE validates
    // all the definition fields from the original YAML below.
    if !envelope
        .get("attributes")
        .and_then(serde_json::Value::as_array)
        .is_some_and(|attrs| {
            !attrs.is_empty()
                && attrs
                    .iter()
                    .all(|attr| attr.get("type").is_some_and(serde_json::Value::is_object))
        })
    {
        return Err(cue_error(
            "authored enum check requires an enum-only definition",
        ));
    }
    reject_ambiguous_cue_yaml_numbers(&bytes)
        .map_err(|err| cue_error(format!("{}: {err}", path.display())))?;
    fs::write(&source, bytes).map_err(cue_error)?;
    // Decode YAML data, never evaluate user-provided CUE in the authoring lane.
    // --list keeps a multi-document file distinguishable from one definition.
    let converted = import_yaml_documents(&source, &generated, &["authoredEnumDocuments"])
        .output()
        .map_err(cue_error)?;
    if !converted.status.success() {
        return Err(cue_error(format!(
            "could not decode authored enum YAML ({}): {}",
            converted.status,
            String::from_utf8_lossy(&converted.stderr).trim()
        )));
    }
    let registry = CueRegistry::snapshot(
        &[generated],
        None,
        &[
            (
                "package_policy.cue",
                include_str!("../../cue-native/package-policy.cue"),
            ),
            (
                "authored_enum_policy.cue",
                include_str!("../../cue-native/authored-enum-policy.cue"),
            ),
        ],
    )?;
    // Export the whole result to force concreteness of every declaration.
    // The validated authoring document remains private, including on failure.
    #[derive(Deserialize)]
    struct CheckResult {
        findings: Vec<PolicyFinding>,
    }
    let CheckResult { findings } = registry.export("authoredEnumCheck")?;
    if findings.is_empty() {
        Ok(())
    } else {
        Err(policy_findings(findings, "cue-authored-enum"))
    }
}

pub(crate) fn load_dependency_free_package(
    files: &[PathBuf],
    policy: Option<&Path>,
    command: &str,
) -> Result<(ResolvedTelemetrySchema, Option<DiagnosticMessages>), DiagnosticMessages> {
    let cue = CueRegistry::snapshot(
        files,
        policy,
        &[("package.cue", include_str!("../../cue-native/package.cue"))],
    )?;
    let dependencies: Vec<SchemaUrl> = cue.export("resolvedRegistry.dependencies.closure")?;
    if !dependencies.is_empty() {
        return Err(cue_error(format!(
            "CUE {command} supports only registries without dependencies"
        )));
    }
    let warnings = cue.validate()?;
    let wire = cue.export("publicationArtifacts.resolved")?;
    Ok((wire, warnings))
}

pub(crate) fn forge_dependency_free_package(
    wire: ResolvedTelemetrySchema,
) -> Result<ForgeResolvedRegistry, DiagnosticMessages> {
    if !wire.dependencies.is_empty() {
        return Err(cue_error("expected a package without dependencies"));
    }
    let mut registry =
        ForgeResolvedRegistry::try_from_resolved_schema(wire, &mut NullSchemaResolver)
            .into_result_failing_non_fatal()
            .map_err(cue_error)?;
    let _ = registry
        .dependency_graph
        .insert(registry.schema_url.clone(), Vec::new());
    Ok(registry)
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
    guard_cue_registry_with_finding_filters(
        files,
        (cue_policy, false),
        v2,
        policy,
        registry_args,
        policy_args,
        config,
    )
    .map(|_| ())
}

/// Filters apply only to explicitly selected CUE policies in callers that
/// attach the returned modifier to their immutable check/package snapshot.
pub(super) fn guard_cue_registry_with_finding_filters(
    files: &[PathBuf],
    (cue_policy, filters_allowed): (Option<&Path>, bool),
    v2: bool,
    policy: &EffectivePolicyConfig,
    registry_args: &RegistryArgs,
    policy_args: &PolicyArgs,
    config: Option<&WeaverConfig>,
) -> Result<Option<FindingModifier>, DiagnosticMessages> {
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
            || config.is_some_and(|c| c.policy.paths.is_some() || c.policy.timeout.is_some())
        {
            return Err(cue_error(
                "CUE registry policies do not support Weaver's Rego policy paths, timeout, or coverage",
            ));
        }
        if !filters_allowed
            && (!policy.finding_filters.is_empty()
                || config.is_some_and(|c| c.policy.finding_filters.is_some()))
        {
            return Err(cue_error(
                "configured finding filters require an explicit --cue-policy-file on CUE registry check or package",
            ));
        }
        let matchers = policy
            .finding_filters
            .iter()
            .map(FindingMatcher::try_from)
            .collect::<Result<Vec<_>, _>>()
            .map_err(crate::weaver::Error::from)?;
        return Ok(FindingModifier::from_matchers(matchers));
    } else if !policy.skip_policies {
        return Err(cue_error("the CUE backend cannot enforce Weaver policies; select --cue-policy-file, use a YAML registry, or explicitly disable policies with --skip-policies=true"));
    }
    Ok(None)
}

#[cfg(test)]
mod tests {
    use super::{import_yaml_documents, strict_yaml_preflight};
    use std::path::Path;

    #[test]
    fn strict_yaml_preflight_rejects_ambiguous_source() {
        for bytes in [
            b"field: 1\nfield: 1\n".as_slice(),
            b"field: {<<: {other: 1}}\n",
            b"field: !weaver data\n",
        ] {
            assert!(strict_yaml_preflight(bytes).is_err(), "{bytes:?}");
        }
        let value = strict_yaml_preflight(b"exact: 9007199254740993\n").expect("valid YAML");
        assert_eq!(value["exact"].as_i64(), Some(9_007_199_254_740_993));
    }

    #[test]
    fn yaml_import_keeps_the_source_and_document_boundaries() {
        let command = import_yaml_documents(
            Path::new("source.yaml"),
            Path::new("generated.cue"),
            &["_outer", "\"literal-key\""],
        );
        assert_eq!(command.get_program(), "cue");
        assert_eq!(
            command.get_args().collect::<Vec<_>>(),
            [
                "import",
                "-p",
                "registry",
                "--list",
                "-l",
                "_outer:",
                "-l",
                "\"literal-key\":",
                "yaml:",
                "source.yaml",
                "-o",
                "generated.cue",
            ]
        );
    }
}
