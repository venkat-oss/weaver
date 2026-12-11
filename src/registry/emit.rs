// SPDX-License-Identifier: Apache-2.0

//! Emit a semantic convention registry to an OTLP receiver.

use clap::Args;

use log::info;
use serde::Deserialize;
use std::path::{Path, PathBuf};
use weaver_common::diagnostic::{DiagnosticMessages, ResultExt};
use weaver_common::log_success;
use weaver_emit::{emit, ExporterConfig, RegistryVersion};

use crate::registry::cue::{cue_error, guard_cue_registry, CueRegistry};
use crate::registry::{load_config, PolicyArgs, RegistryArgs};
use crate::weaver::WeaverEngine;
use crate::{DiagnosticArgs, ExitDirectives};
use weaver_common::vdir::{VirtualDirectoryLoader, VirtualDirectoryPath};
use weaver_config::{WeaverCommand, WeaverConfig};
use weaver_forge::v2::{
    attribute::Attribute,
    event::{Event, EventAttribute},
    metric::{Metric, MetricAttribute},
    registry::{ForgeResolvedRegistry, Refinements, Registry},
    span::{Span, SpanAttribute},
};
use weaver_macros::weaver_command;
use weaver_semconv::{
    schema_url::SchemaUrl,
    v2::{
        attribute::{AttributeType, Examples, PrimitiveOrArrayTypeSpec, RequirementLevel},
        metric::InstrumentSpec,
        signal_id::SignalId,
        span::SpanKindSpec,
        CommonFields,
    },
};

/// Emit a resolved registry as OTLP or to stdout.
#[weaver_command(section = "emit")]
#[derive(Debug, Args, WeaverCommand)]
pub struct RegistryEmitArgs {
    /// Parameters to specify the semantic convention registry
    #[command(flatten)]
    #[shared(registry)]
    registry: RegistryArgs,

    /// Standalone CUE registry source (repeat for multiple files).
    #[arg(long, conflicts_with = "registry")]
    #[config]
    cue_file: Option<Vec<PathBuf>>,

    /// Preview local flat V2 YAML events, histograms, and spans through CUE on stdout.
    /// Requires explicit -r, --v2, --stdout and --skip-policies; never sends OTLP.
    #[arg(long, conflicts_with_all = ["cue_file", "cue_policy_file", "endpoint"])]
    cue_local_directory: bool,

    /// CUE policy to enforce before emitting telemetry.
    #[arg(long)]
    #[config]
    cue_policy_file: Option<PathBuf>,

    /// Policy parameters
    #[command(flatten)]
    #[shared(policy)]
    policy: PolicyArgs,

    /// Parameters to specify the diagnostic format.
    #[command(flatten)]
    #[shared(diagnostic)]
    pub diagnostic: DiagnosticArgs,

    /// Write the telemetry to standard output
    #[arg(long, num_args = 0..=1, default_missing_value = "true")]
    #[config(default = "false")]
    stdout: Option<bool>,

    /// Endpoint for the OTLP receiver. When not set here or in the config file,
    /// `OTEL_EXPORTER_OTLP_<SIGNAL>_ENDPOINT`, then `OTEL_EXPORTER_OTLP_ENDPOINT`,
    /// apply. The default is `http://localhost:4317`.
    #[arg(long)]
    #[config]
    endpoint: Option<String>,
}

// Deserialize only the fields used by the exporter; Forge's flattened
// attribute types with deny_unknown_fields do not round-trip via serde.
#[derive(Deserialize)]
struct CueEmitSignals {
    events: Vec<CueEmitSignal<CueEmitEvent>>,
    metrics: Vec<CueEmitSignal<CueEmitMetric>>,
    spans: Vec<CueEmitSignal<CueEmitSpan>>,
}

#[derive(Deserialize)]
struct CueEmitSignal<T> {
    #[serde(flatten)]
    signal: T,
    attributes: Vec<CueEmitAttribute>,
}

#[derive(Deserialize)]
struct CueEmitAttribute {
    key: String,
    r#type: AttributeType,
    examples: Option<Examples>,
    requirement_level: RequirementLevel,
}

impl CueEmitAttribute {
    fn into_parts(self) -> (Attribute, RequirementLevel) {
        (
            Attribute {
                key: self.key,
                r#type: self.r#type,
                examples: self.examples,
                common: Default::default(),
                provenance: Default::default(),
            },
            self.requirement_level,
        )
    }
}

#[derive(Deserialize)]
struct CueEmitEvent {
    name: SignalId,
}

#[derive(Deserialize)]
struct CueEmitMetric {
    name: SignalId,
    instrument: InstrumentSpec,
    unit: String,
    brief: String,
}

#[derive(Deserialize)]
struct CueEmitSpan {
    r#type: SignalId,
    kind: SpanKindSpec,
}

impl CueEmitSignals {
    fn into_forge(self, schema_url: SchemaUrl) -> ForgeResolvedRegistry {
        let events = self
            .events
            .into_iter()
            .map(|event| Event {
                name: event.signal.name,
                attributes: event
                    .attributes
                    .into_iter()
                    .map(|attribute| {
                        let (base, requirement_level) = attribute.into_parts();
                        EventAttribute {
                            base,
                            requirement_level,
                        }
                    })
                    .collect(),
                requirement_level: None,
                entity_associations: vec![],
                common: Default::default(),
                provenance: Default::default(),
            })
            .collect();
        let metrics = self
            .metrics
            .into_iter()
            .map(|metric| Metric {
                name: metric.signal.name,
                instrument: metric.signal.instrument,
                unit: metric.signal.unit,
                attributes: metric
                    .attributes
                    .into_iter()
                    .map(|attribute| {
                        let (base, requirement_level) = attribute.into_parts();
                        MetricAttribute {
                            base,
                            requirement_level,
                        }
                    })
                    .collect(),
                requirement_level: None,
                entity_associations: vec![],
                common: CommonFields {
                    brief: metric.signal.brief,
                    ..Default::default()
                },
                provenance: Default::default(),
            })
            .collect();
        let spans = self
            .spans
            .into_iter()
            .map(|span| Span {
                r#type: span.signal.r#type,
                kind: span.signal.kind,
                name: Default::default(),
                attributes: span
                    .attributes
                    .into_iter()
                    .map(|attribute| {
                        let (base, requirement_level) = attribute.into_parts();
                        SpanAttribute {
                            base,
                            requirement_level,
                            sampling_relevant: None,
                        }
                    })
                    .collect(),
                requirement_level: None,
                entity_associations: vec![],
                common: Default::default(),
                provenance: Default::default(),
            })
            .collect();
        ForgeResolvedRegistry {
            schema_url,
            registry: Registry {
                attributes: vec![],
                attribute_groups: vec![],
                spans,
                metrics,
                events,
                entities: vec![],
            },
            refinements: Refinements {
                spans: vec![],
                metrics: vec![],
                events: vec![],
                entities: vec![],
            },
            dependencies: Default::default(),
            dependency_graph: Default::default(),
        }
    }
}

fn emit_local_directory(path: &Path) -> Result<ExitDirectives, DiagnosticMessages> {
    let (cue, mut warnings) = super::cue_directory_check::snapshot_local_for_emit(path)?;
    if let Some(extra) = cue.validate()? {
        warnings.extend(extra);
    }
    let schema_url: SchemaUrl = cue.export("resolvedRegistry.publication.schema_url")?;
    let signals: CueEmitSignals = cue.export("materialized")?;
    if signals
        .metrics
        .iter()
        .any(|metric| metric.signal.instrument != InstrumentSpec::Histogram)
        || signals
            .metrics
            .iter()
            .flat_map(|signal| &signal.attributes)
            .chain(signals.events.iter().flat_map(|signal| &signal.attributes))
            .chain(signals.spans.iter().flat_map(|signal| &signal.attributes))
            .any(|attribute| {
                !matches!(
                    attribute.r#type,
                    AttributeType::PrimitiveOrArray(
                        PrimitiveOrArrayTypeSpec::Boolean
                            | PrimitiveOrArrayTypeSpec::Int
                            | PrimitiveOrArrayTypeSpec::Double
                            | PrimitiveOrArrayTypeSpec::String
                    )
                )
            })
    {
        return Err(cue_error(
            "local CUE emit supports only base events, histograms, and spans with scalar primitive attributes",
        ));
    }

    let registry = signals.into_forge(schema_url);
    emit(
        RegistryVersion::V2(&registry),
        registry.schema_url.as_str(),
        &ExporterConfig::Stdout,
    )
    .combine_diag_msgs_with(&warnings)?;
    log_success(format!(
        "Emitted CUE registry `{}`",
        registry.schema_url.as_str()
    ));
    Ok(ExitDirectives {
        exit_code: 0,
        warnings: Some(warnings),
    })
}

/// Emit telemetry examples from the resolved registry.
pub(crate) fn command(
    args: &RegistryEmitArgs,
    cfg: Option<&WeaverConfig>,
    vdir_loader: &VirtualDirectoryLoader,
) -> Result<ExitDirectives, DiagnosticMessages> {
    let cmd_config = load_config(args, cfg)?;
    if args.cue_local_directory {
        let Some(VirtualDirectoryPath::LocalFolder { path }) = &args.registry.registry else {
            return Err(cue_error(
                "local CUE emit requires explicit -r with a flat local directory",
            ));
        };
        if args.stdout != Some(true)
            || cmd_config.config.endpoint.is_some()
            || args.diagnostic.to_effective(cfg).diagnostic_stdout
        {
            return Err(cue_error(
                "local CUE emit requires explicit --stdout, diagnostics on stderr, and no OTLP endpoint",
            ));
        }
        if args.registry.v2 != Some(true)
            || cmd_config.registry.follow_symlinks
            || cmd_config.registry.include_unreferenced
            || !cmd_config.resolve.schema_url_overrides.is_empty()
            || cmd_config.config.cue_file.is_some()
            || cmd_config.config.cue_policy_file.is_some()
            || cfg.is_some_and(|config| config.registry.path.is_some())
            || weaver_common::diagnostic::is_future_mode_enabled()
        {
            return Err(cue_error(
                "local CUE emit requires explicit --v2 and does not accept source or resolution overrides",
            ));
        }
        if args.policy.skip_policies != Some(true)
            || args.policy.policies.is_some()
            || args.policy.policy_timeout.is_some()
            || args.policy.display_policy_coverage.is_some()
            || cfg.is_some_and(|config| {
                config.policy.paths.is_some()
                    || config.policy.timeout.is_some()
                    || config.policy.display_policy_coverage.is_some()
                    || config.policy.finding_filters.is_some()
            })
        {
            return Err(cue_error(
                "local CUE emit requires explicit --skip-policies and does not accept other policy settings",
            ));
        }
        return emit_local_directory(Path::new(path));
    }
    let stdout = cmd_config.config.stdout;
    let endpoint = cmd_config.config.endpoint;
    let exporter_config = if stdout {
        ExporterConfig::Stdout
    } else {
        ExporterConfig::Otlp { endpoint }
    };
    if let Some(files) = &cmd_config.config.cue_file {
        let cue_policy = cmd_config.config.cue_policy_file.as_deref();
        guard_cue_registry(
            files,
            cue_policy,
            cmd_config.registry.v2,
            &cmd_config.policy,
            &args.registry,
            &args.policy,
            cfg,
        )?;
        if cmd_config.registry.include_unreferenced {
            return Err(cue_error(
                "CUE emit does not support --include-unreferenced",
            ));
        }
        let cue = CueRegistry::snapshot(files, cue_policy, &[])?;
        let warnings = cue.validate()?;
        let schema_url: SchemaUrl = cue.export("resolvedRegistry.publication.schema_url")?;
        let signals: CueEmitSignals = cue.export("materialized")?;
        let registry = signals.into_forge(schema_url);
        let empty_diagnostics = DiagnosticMessages::empty();
        emit(
            RegistryVersion::V2(&registry),
            registry.schema_url.as_str(),
            &exporter_config,
        )
        .combine_diag_msgs_with(warnings.as_ref().unwrap_or(&empty_diagnostics))?;
        log_success(format!(
            "Emitted CUE registry `{}`",
            registry.schema_url.as_str()
        ));
        return Ok(ExitDirectives {
            exit_code: 0,
            warnings,
        });
    }
    if cmd_config.config.cue_policy_file.is_some() {
        return Err(cue_error("--cue-policy-file requires CUE registry files"));
    }

    info!("Weaver Registry Emit");
    info!("Resolving registry `{}`", cmd_config.registry.registry);

    let mut diag_msgs = DiagnosticMessages::empty();
    let weaver = WeaverEngine::new(
        &cmd_config.registry,
        &cmd_config.policy,
        &cmd_config.resolve,
        vdir_loader,
    );
    let resolved = weaver.load_and_resolve_main(&mut diag_msgs)?;
    match resolved {
        crate::weaver::Resolved::V2(v) => {
            info!("Emitting v2 registry `{}`", cmd_config.registry.registry);
            emit(
                RegistryVersion::V2(v.template_schema()),
                &cmd_config.registry.registry.to_string(),
                &exporter_config,
            )
            .combine_diag_msgs_with(&diag_msgs)?;
        }
        crate::weaver::Resolved::V1(v) => {
            info!("Emitting v1 registry `{}`", cmd_config.registry.registry);
            emit(
                RegistryVersion::V1(v.template_schema()),
                &cmd_config.registry.registry.to_string(),
                &exporter_config,
            )
            .combine_diag_msgs_with(&diag_msgs)?;
        }
    }
    log_success(format!(
        "Emitted registry `{}`",
        cmd_config.registry.registry
    ));

    if diag_msgs.has_error() {
        return Err(diag_msgs);
    }

    Ok(ExitDirectives {
        exit_code: 0,
        warnings: Some(diag_msgs),
    })
}

#[cfg(test)]
mod tests {
    use crate::cli::{Cli, Commands};
    use crate::registry::emit::RegistryEmitArgs;
    use crate::registry::{PolicyArgs, RegistryArgs, RegistryCommand, RegistrySubCommand};
    use crate::run_command;
    use weaver_common::vdir::VirtualDirectoryPath;

    #[test]
    fn test_config_cli_consistency() {
        use crate::registry::tests::assert_config_cli_consistency;
        assert_config_cli_consistency::<RegistryEmitArgs>();
    }

    #[test]
    fn test_registry_emit() {
        let cli = Cli {
            debug: 1,
            quiet: false,
            future: false,
            allow_git_credentials: false,
            config: None,
            vdir_max_size: None,
            vdir_max_archive_files: None,
            command: Some(Commands::Registry(RegistryCommand {
                command: RegistrySubCommand::Emit(RegistryEmitArgs {
                    registry: RegistryArgs {
                        registry: Some(VirtualDirectoryPath::LocalFolder {
                            path: "crates/weaver_emit/data/".to_owned(),
                        }),
                        ..Default::default()
                    },
                    cue_file: None,
                    cue_local_directory: false,
                    cue_policy_file: None,
                    policy: PolicyArgs {
                        skip_policies: Some(true),
                        ..Default::default()
                    },
                    diagnostic: Default::default(),
                    stdout: Some(true),
                    endpoint: Some("".to_owned()),
                }),
            })),
        };

        let exit_directive = run_command(&cli);
        // The command should succeed.
        assert_eq!(exit_directive.exit_code, 0);
    }
}
