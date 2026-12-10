// SPDX-License-Identifier: Apache-2.0

//! Snapshot CUE registry inputs before applying a command-specific projection.

use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

use globset::{Glob, GlobSetBuilder};
use serde::{de::DeserializeOwned, Deserialize, Serialize};
use weaver_checker::{NameMatcher, PolicyFinding};
use weaver_common::diagnostic::{DiagnosticMessage, DiagnosticMessages};
use weaver_config::{EffectivePolicyConfig, WeaverConfig};
use weaver_forge::v2::registry::ForgeResolvedRegistry;
use weaver_resolved_schema::v2::ResolvedTelemetrySchema;
use weaver_resolver::NullSchemaResolver;
use weaver_semconv::schema_url::SchemaUrl;

use crate::registry::{Error, PolicyArgs, RegistryArgs};

pub(crate) fn cue_error(error: impl std::fmt::Display) -> DiagnosticMessages {
    Error::Config {
        error: format!("CUE registry: {error}"),
    }
    .into()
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

pub(crate) struct CueRegistry {
    staging: tempfile::TempDir,
    paths: Vec<PathBuf>,
    policy: Option<PathBuf>,
    required_policy_baseline_rule: Option<String>,
    policy_baseline_attached: bool,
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
        let mut registry = Self {
            staging,
            paths,
            policy: policy.map(Path::to_path_buf),
            required_policy_baseline_rule: None,
            policy_baseline_attached: false,
        };
        registry.match_dependency_selectors()?;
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
