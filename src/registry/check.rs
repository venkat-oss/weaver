// SPDX-License-Identifier: Apache-2.0

//! Check a semantic convention registry.

use crate::registry::cue::{
    check_authored_enum, cue_error, guard_cue_registry, guard_cue_registry_with_finding_filters,
    CueRegistry,
};
use crate::registry::{load_config, PolicyArgs, RegistryArgs};
use crate::weaver::WeaverEngine;
use crate::{DiagnosticArgs, ExitDirectives};
use clap::{Args, ValueEnum};
use log::info;
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use weaver_common::diagnostic::DiagnosticMessages;
use weaver_common::vdir::{VirtualDirectoryLoader, VirtualDirectoryPath};
use weaver_config::{WeaverCommand, WeaverConfig};
use weaver_macros::weaver_command;
use weaver_semconv::registry_repo::RegistryRepo;

mod fixed_profile;
mod local_brief_policy;

#[derive(Clone, Copy, Debug, ValueEnum)]
enum SourceArchiveFormat {
    Json,
}

/// Validate a semantic convention registry against policies and schema rules.
#[weaver_command(section = "check")]
#[derive(Debug, Args, WeaverCommand)]
pub struct RegistryCheckArgs {
    /// Parameters to specify the semantic convention registry
    #[command(flatten)]
    #[shared(registry)]
    registry: RegistryArgs,

    /// Parameters to specify the baseline semantic convention registry
    #[arg(long)]
    baseline_registry: Option<VirtualDirectoryPath>,

    /// Standalone CUE registry source (repeat for multiple files).
    #[arg(long, conflicts_with = "registry")]
    #[config]
    cue_file: Option<Vec<PathBuf>>,

    /// Opt in to CUE check for one flat V2 event document, without policy overrides.
    #[arg(long, conflicts_with_all = ["baseline_registry", "cue_file", "cue_authoring_enum_file", "cue_authoring_policy_file", "cue_v1_directory", "cue_v1_event_body_preview", "cue_policy_file", "cue_baseline_file"])]
    cue_local_event_check: bool,

    /// Use the fixed CUE metric brief rule for one pinned local Rego asset (Linux).
    #[arg(long)]
    cue_local_metric_brief_policy: bool,

    /// Check enum member collisions in one authored V2 enum-only YAML definition.
    #[arg(long, conflicts_with_all = ["registry", "baseline_registry", "cue_file", "cue_policy_file", "cue_baseline_file"])]
    cue_authoring_enum_file: Option<PathBuf>,

    /// CUE policy to enforce on raw definitions in a flat local V2 registry.
    #[arg(long, conflicts_with_all = ["baseline_registry", "cue_file", "cue_authoring_enum_file", "cue_policy_file", "cue_baseline_file"])]
    cue_authoring_policy_file: Option<PathBuf>,

    /// Check flat local V1 authored YAML through the V2 CUE model.
    /// Requires effective policy skipping; does not change default input routing.
    #[arg(long, conflicts_with_all = ["baseline_registry", "cue_file", "cue_authoring_enum_file", "cue_authoring_policy_file", "cue_policy_file", "cue_baseline_file"])]
    cue_v1_directory: bool,

    /// Include bounded nested directories in explicit local V1 input.
    #[arg(long, requires = "cue_v1_directory")]
    cue_v1_recursive: bool,

    /// Emit the already-checked V1 input bytes and digests to stdout as JSON.
    #[arg(long, value_enum, requires = "cue_v1_directory")]
    cue_v1_source_archive: Option<SourceArchiveFormat>,

    /// Preview one authored V1 event body and why V2 cannot publish it.
    #[arg(long, conflicts_with_all = ["registry", "baseline_registry", "cue_file", "cue_authoring_enum_file", "cue_authoring_policy_file", "cue_v1_directory", "cue_policy_file", "cue_baseline_file"])]
    cue_v1_event_body_preview: Option<PathBuf>,

    /// Separate baseline CUE registry source for span removal checks.
    #[arg(long, conflicts_with = "baseline_registry")]
    #[config]
    cue_baseline_file: Option<Vec<PathBuf>>,

    /// CUE policy to enforce after materializing the registry.
    #[arg(long)]
    #[config]
    cue_policy_file: Option<PathBuf>,

    /// Select a fixed CUE policy for one explicit local CUE model.
    #[arg(long, value_enum, requires = "cue_file", conflicts_with_all = ["baseline_registry", "cue_local_event_check", "cue_authoring_enum_file", "cue_authoring_policy_file", "cue_v1_directory", "cue_v1_event_body_preview", "cue_policy_file", "cue_baseline_file"])]
    cue_policy_profile: Option<fixed_profile::Profile>,

    /// Policy parameters
    #[command(flatten)]
    #[shared(policy)]
    policy: PolicyArgs,

    /// Parameters to specify the diagnostic format.
    #[command(flatten)]
    #[shared(diagnostic)]
    pub diagnostic: DiagnosticArgs,
}

#[cfg(not(feature = "paired-local-v2-stats-native-only"))]
impl RegistryCheckArgs {
    /// Only these command branches return diagnostics without emitting any
    /// other payload. Refuse new/alternate selectors before command dispatch.
    pub(crate) fn admits_fixed_diagnostics(&self, cfg: Option<&WeaverConfig>) -> bool {
        if self.cue_policy_profile.is_some() || self.cue_local_metric_brief_policy {
            // Separate bounded policies and presentation are not implicitly
            // composable. Refuse these effects before model intake.
            return false;
        }
        let Ok(effective) = load_config(self, cfg) else {
            return false;
        };
        self.registry.v2 == Some(true)
            && matches!(
                &self.registry.registry,
                Some(VirtualDirectoryPath::LocalFolder { .. })
            )
            && self.baseline_registry.is_none()
            && !self.cue_v1_directory
            && !self.cue_v1_recursive
            && self.cue_v1_source_archive.is_none()
            && self.cue_v1_event_body_preview.is_none()
            && self.cue_authoring_enum_file.is_none()
            && self.cue_authoring_policy_file.is_none()
            && effective.config.cue_file.is_none()
            && effective.config.cue_policy_file.is_none()
            && effective.config.cue_baseline_file.is_none()
            && !effective.registry.follow_symlinks
            && !effective.policy.display_policy_coverage
            && effective
                .policy
                .policies
                .iter()
                .all(|policy| matches!(policy, VirtualDirectoryPath::LocalFolder { .. }))
    }
}

/// Check a semantic convention registry.
pub(crate) fn command(
    args: &RegistryCheckArgs,
    cfg: Option<&WeaverConfig>,
    vdir_loader: &VirtualDirectoryLoader,
) -> Result<ExitDirectives, DiagnosticMessages> {
    let cmd_config = load_config(args, cfg)?;
    let explicitly_requested_v2 = args
        .registry
        .v2
        .or_else(|| cfg.and_then(|cfg| cfg.registry.v2));
    if args.cue_local_metric_brief_policy {
        let Some(VirtualDirectoryPath::LocalFolder { path }) = &args.registry.registry else {
            return Err(cue_error(
                "local metric brief policy requires an explicit local registry",
            ));
        };
        if args.registry.v2 != Some(true)
            || weaver_common::diagnostic::is_future_mode_enabled()
            || args.registry.follow_symlinks.is_some()
            || args.registry.include_unreferenced.is_some()
            || args.baseline_registry.is_some()
            || args.cue_local_event_check
            || args.cue_authoring_policy_file.is_some()
            || args.cue_authoring_enum_file.is_some()
            || args.cue_v1_directory
            || args.cue_v1_event_body_preview.is_some()
            || args.cue_policy_profile.is_some()
            || cmd_config.config.cue_file.is_some()
            || cmd_config.config.cue_baseline_file.is_some()
            || cmd_config.config.cue_policy_file.is_some()
            || args.policy.skip_policies.is_some()
            || cmd_config.policy.skip_policies
            || args.policy.display_policy_coverage.is_some()
            || args.policy.policies.is_some()
            || !cmd_config.policy.policies.is_empty()
            || cfg.is_some_and(|c| {
                c.policy != Default::default()
                    || c.registry.path.is_some()
                    || c.registry.follow_symlinks.is_some()
                    || c.registry.include_unreferenced.is_some()
            })
            || unsupported_directory_options(
                &args.policy,
                &cmd_config.registry,
                &cmd_config.policy,
                &cmd_config.resolve,
                cfg,
            )
        {
            return Err(cue_error("local metric brief policy refuses alternate registry, policy, resolution, or future modes"));
        }
        return local_brief_policy::check(Path::new(path));
    }
    if let Some(profile) = args.cue_policy_profile {
        // Do not let CLI precedence hide a configured alternative model,
        // policy, or a future command setting the fixed profile cannot honor.
        let configured_check = cfg
            .map(|cfg| {
                cfg.command_config::<std::collections::BTreeMap<String, serde_json::Value>>("check")
            })
            .transpose()
            .map_err(cue_error)?;
        let files = args.cue_file.as_deref().ok_or_else(|| {
            cue_error("named CUE policy profile requires one explicit --cue-file")
        })?;
        if files.len() != 1
            || args.registry.v2 != Some(true)
            || configured_check.is_some_and(|section| !section.is_empty())
            || cmd_config.config.cue_policy_file.is_some()
            || cmd_config.config.cue_baseline_file.is_some()
            || args.policy.skip_policies.is_some()
            || args.policy.display_policy_coverage.is_some()
            || args.registry.follow_symlinks.is_some()
            || args.registry.include_unreferenced.is_some()
            || weaver_common::diagnostic::is_future_mode_enabled()
            || cfg.is_some_and(|cfg| {
                cfg.policy.skip.is_some()
                    || cfg.policy.display_policy_coverage.is_some()
                    || cfg.registry.follow_symlinks.is_some()
                    || cfg.registry.include_unreferenced.is_some()
            })
            || unsupported_directory_options(
                &args.policy,
                &cmd_config.registry,
                &cmd_config.policy,
                &cmd_config.resolve,
                cfg,
            )
        {
            return Err(cue_error(
                "named CUE policy profile requires explicit --v2, one local CUE model, and no baseline, policy, resolution, or future-mode overrides",
            ));
        }
        guard_cue_registry(
            files,
            Some(Path::new(profile.provenance())),
            cmd_config.registry.v2,
            &cmd_config.policy,
            &args.registry,
            &args.policy,
            cfg,
        )?;
        let warnings = fixed_profile::check(profile, files)?;
        return Ok(ExitDirectives {
            exit_code: 0,
            warnings,
        });
    }
    if args.cue_local_event_check {
        let Some(VirtualDirectoryPath::LocalFolder { path }) = &args.registry.registry else {
            return Err(cue_error(
                "CUE local event check requires explicit --registry with a local directory",
            ));
        };
        if weaver_common::diagnostic::is_future_mode_enabled() {
            return Err(cue_error("CUE local event check does not accept --future"));
        }
        if args.registry.v2 != Some(true)
            || cmd_config.config.cue_file.is_some()
            || cmd_config.config.cue_baseline_file.is_some()
            || cmd_config.config.cue_policy_file.is_some()
            || cmd_config.policy.skip_policies
            || args.policy.skip_policies.is_some()
            || args.policy.display_policy_coverage.is_some()
            || args.policy.policies.is_some()
            || !cmd_config.policy.policies.is_empty()
            || cfg.is_some_and(|cfg| {
                cfg.policy.skip.is_some() || cfg.policy.display_policy_coverage.is_some()
            })
            || unsupported_directory_options(
                &args.policy,
                &cmd_config.registry,
                &cmd_config.policy,
                &cmd_config.resolve,
                cfg,
            )
        {
            return Err(cue_error(
                "CUE local event check requires explicit --v2 and no baseline, resolution, or policy overrides",
            ));
        }
        let warnings =
            super::cue_directory_check::diagnostic_pilot::check_event_directory(Path::new(path))?;
        return Ok(ExitDirectives {
            exit_code: 0,
            warnings: Some(warnings),
        });
    }
    if let Some(path) = &args.cue_v1_event_body_preview {
        if cfg.is_some_and(|cfg| cfg.registry.path.is_some())
            || cmd_config.config.cue_file.is_some()
            || cmd_config.config.cue_baseline_file.is_some()
            || cmd_config.config.cue_policy_file.is_some()
            || cmd_config.registry.v2
            || cmd_config.policy.skip_policies
            || args.policy.policies.is_some()
            || !cmd_config.policy.policies.is_empty()
            || unsupported_directory_options(
                &args.policy,
                &cmd_config.registry,
                &cmd_config.policy,
                &cmd_config.resolve,
                cfg,
            )
        {
            return Err(cue_error(
                "CUE event body preview does not accept registry, resolution, or policy options",
            ));
        }
        super::cue_event_body_preview::preview(path)?;
        return Ok(ExitDirectives {
            exit_code: 0,
            warnings: None,
        });
    }
    if args.cue_v1_directory {
        let VirtualDirectoryPath::LocalFolder { path } = &cmd_config.registry.registry else {
            return Err(cue_error("CUE V1 check requires a flat local directory"));
        };
        if cmd_config.config.cue_file.is_some()
            || cmd_config.config.cue_baseline_file.is_some()
            || cmd_config.config.cue_policy_file.is_some()
            || !cmd_config.policy.skip_policies
            || cmd_config.registry.v2
            || args.policy.policies.is_some()
            || !cmd_config.policy.policies.is_empty()
            || unsupported_directory_options(
                &args.policy,
                &cmd_config.registry,
                &cmd_config.policy,
                &cmd_config.resolve,
                cfg,
            )
        {
            return Err(cue_error(
                "CUE V1 directory check requires policy skipping and no other registry, resolution, or policy options",
            ));
        }
        let warnings = if matches!(args.cue_v1_source_archive, Some(SourceArchiveFormat::Json)) {
            if args.diagnostic.to_effective(cfg).diagnostic_stdout {
                return Err(cue_error(
                    "CUE V1 source archive requires diagnostics on stderr",
                ));
            }
            let (archive, warnings) =
                super::cue_directory_check::archive_v1(Path::new(path), args.cue_v1_recursive)?;
            io::stdout().lock().write_all(&archive).map_err(cue_error)?;
            warnings
        } else {
            super::cue_directory_check::check_v1(Path::new(path), args.cue_v1_recursive)?
        };
        return Ok(ExitDirectives {
            exit_code: 0,
            warnings,
        });
    }
    if let Some(policy) = &args.cue_authoring_policy_file {
        let VirtualDirectoryPath::LocalFolder { path } = &cmd_config.registry.registry else {
            return Err(cue_error(
                "CUE authoring policy requires a flat local V2 registry directory",
            ));
        };
        if cmd_config.config.cue_file.is_some()
            || cmd_config.config.cue_baseline_file.is_some()
            || cmd_config.config.cue_policy_file.is_some()
            || cmd_config.policy.skip_policies
            || explicitly_requested_v2 == Some(false)
            || args.policy.policies.is_some()
            || !cmd_config.policy.policies.is_empty()
            || unsupported_directory_options(
                &args.policy,
                &cmd_config.registry,
                &cmd_config.policy,
                &cmd_config.resolve,
                cfg,
            )
        {
            return Err(cue_error(
                "CUE authoring policy does not accept these registry, resolution, or policy options",
            ));
        }
        let warnings = super::cue_directory_check::check(Path::new(path), Some(policy))?;
        return Ok(ExitDirectives {
            exit_code: 0,
            warnings,
        });
    }
    if let Some(path) = &args.cue_authoring_enum_file {
        if cmd_config.config.cue_file.is_some()
            || cmd_config.config.cue_policy_file.is_some()
            || cmd_config.config.cue_baseline_file.is_some()
            || cmd_config.registry.follow_symlinks
            || cmd_config.registry.include_unreferenced
        {
            return Err(cue_error(
                "authored enum check does not accept registry, baseline, or custom policy options",
            ));
        }
        // A fixed built-in policy is active for this lane; validate the same
        // policy restrictions as the strict CUE registry path.
        guard_cue_registry(
            std::slice::from_ref(path),
            Some(path),
            cmd_config.registry.v2,
            &cmd_config.policy,
            &args.registry,
            &args.policy,
            cfg,
        )?;
        check_authored_enum(path)?;
        return Ok(ExitDirectives {
            exit_code: 0,
            warnings: None,
        });
    }
    if let Some(files) = &cmd_config.config.cue_file {
        if args.baseline_registry.is_some() {
            return Err(cue_error("CUE check does not support baseline comparison"));
        }
        let cue_policy = cmd_config.config.cue_policy_file.as_deref();
        let finding_modifier = guard_cue_registry_with_finding_filters(
            files,
            (cue_policy, args.cue_policy_file.is_some()),
            cmd_config.registry.v2,
            &cmd_config.policy,
            &args.registry,
            &args.policy,
            cfg,
        )?;
        let mut registry = CueRegistry::snapshot(files, cue_policy, &[])?
            .with_policy_finding_modifier(finding_modifier);
        if let Some(baseline_files) = &cmd_config.config.cue_baseline_file {
            if baseline_files.is_empty() || cue_policy.is_none() {
                return Err(cue_error(
                    "--cue-baseline-file requires a baseline and an explicit CUE policy",
                ));
            }
            let baseline = CueRegistry::snapshot(
                baseline_files,
                None,
                &[(
                    "baseline_policy_source.cue",
                    include_str!("../../cue-native/policy-baseline.cue"),
                )],
            )?;
            registry.attach_policy_baseline(&baseline)?;
        }
        let warnings = registry.validate()?;
        return Ok(ExitDirectives {
            exit_code: 0,
            warnings,
        });
    }
    if cmd_config.config.cue_baseline_file.is_some() {
        return Err(cue_error("--cue-baseline-file requires CUE registry files"));
    }
    if cmd_config.config.cue_policy_file.is_some() {
        return Err(cue_error("--cue-policy-file requires CUE registry files"));
    }
    #[cfg(not(feature = "legacy-rego"))]
    if !cmd_config.policy.skip_policies
        && args.baseline_registry.is_none()
        && cmd_config.policy.policies.is_empty()
    {
        use VirtualDirectoryPath::LocalFolder;

        if !weaver_checker::REGO_AVAILABLE {
            if let LocalFolder { path } = &cmd_config.registry.registry {
                if explicitly_requested_v2 == Some(false)
                    || unsupported_directory_options(
                        &args.policy,
                        &cmd_config.registry,
                        &cmd_config.policy,
                        &cmd_config.resolve,
                        cfg,
                    )
                {
                    return Err(cue_error(
                        "local V2 directory check does not accept these registry, resolution, or policy options",
                    ));
                }
                let warnings = crate::registry::cue_directory_check::check(Path::new(path), None)?;
                return Ok(ExitDirectives {
                    exit_code: 0,
                    warnings,
                });
            }
        }
    }
    let mut diag_msgs = DiagnosticMessages::empty();
    info!("Weaver Registry Check");
    info!("Checking registry `{}`", cmd_config.registry.registry);
    let weaver = WeaverEngine::new(
        &cmd_config.registry,
        &cmd_config.policy,
        &cmd_config.resolve,
        vdir_loader,
    );

    // Initialize the main registry.
    let main_resolved = weaver.load_and_resolve_main(&mut diag_msgs)?;

    // Initialize the baseline registry if provided.
    let baseline = if let Some(br) = args.baseline_registry.as_ref() {
        // ignore non-fatal loading warnings for baseline.
        let mut ignored = DiagnosticMessages::empty();
        let registry_repo = RegistryRepo::try_new_with_loader(None, br, &mut vec![], vdir_loader)?;
        Some(weaver.load_and_resolve_repo(registry_repo, &mut ignored)?)
    } else {
        None
    };

    main_resolved.check_after_resolution_policy(&mut diag_msgs)?;
    // Now the comparison.
    if let Some(b) = baseline {
        main_resolved.check_comparison_after_resolution(&b, &mut diag_msgs)?;
    }

    if !diag_msgs.is_empty() {
        return Err(diag_msgs);
    }

    Ok(ExitDirectives {
        exit_code: 0,
        warnings: None,
    })
}

fn unsupported_directory_options(
    policy_args: &PolicyArgs,
    registry: &weaver_config::EffectiveRegistryConfig,
    policy: &weaver_config::EffectivePolicyConfig,
    resolve: &weaver_config::EffectiveResolveConfig,
    cfg: Option<&WeaverConfig>,
) -> bool {
    registry.follow_symlinks
        || registry.include_unreferenced
        || policy.display_policy_coverage
        || policy_args.policy_timeout.is_some()
        || !policy.finding_filters.is_empty()
        || !resolve.schema_url_overrides.is_empty()
        || cfg.is_some_and(|cfg| {
            cfg.policy.paths.is_some()
                || cfg.policy.timeout.is_some()
                || cfg.policy.finding_filters.is_some()
        })
}

#[cfg(test)]
mod tests {
    use crate::cli::{Cli, Commands};
    use crate::registry::check::RegistryCheckArgs;
    use crate::registry::{
        semconv_registry, PolicyArgs, RegistryArgs, RegistryCommand, RegistrySubCommand,
    };
    use crate::run_command;
    use weaver_common::vdir::{VirtualDirectoryLoader, VirtualDirectoryPath};

    #[test]
    fn test_config_cli_consistency() {
        use crate::registry::tests::assert_config_cli_consistency;
        assert_config_cli_consistency::<RegistryCheckArgs>();
    }

    #[cfg(feature = "legacy-rego")]
    #[test]
    fn test_policy_finding_filter_config_reaches_engine() {
        use clap::Parser;
        let dir = tempfile::tempdir().unwrap();
        let policy = dir.path().join("test.rego");
        std::fs::write(
            &policy,
            r#"
            package after_resolution
            import rego.v1
            deny contains {"id": "test_removed", "message": "removed", "level": "violation", "signal_type": "entity", "signal_name": "device"}
        "#,
        )
        .unwrap();
        let config = dir.path().join(".weaver.toml");
        std::fs::write(
            &config,
            r#"
            [[policy.finding_filters]]
            exclude = ["test_removed"]
            signal_type = "entity"
            signal_names = ["dev*"]
        "#,
        )
        .unwrap();
        let model = dir.path().join("model");
        std::fs::create_dir_all(&model).unwrap();
        std::fs::write(
            model.join("registry.yaml"),
            r#"
            groups:
              - id: registry.example
                type: attribute_group
                brief: Example attributes.
                attributes:
                  - id: example.name
                    type: string
                    brief: Example name.
                    stability: development
                    examples: [example]
        "#,
        )
        .unwrap();
        let cli = Cli::try_parse_from([
            "weaver",
            "--config",
            config.to_str().unwrap(),
            "registry",
            "check",
            "-r",
            model.to_str().unwrap(),
            "-p",
            policy.to_str().unwrap(),
        ])
        .unwrap();
        assert_eq!(run_command(&cli).exit_code, 0);
        std::fs::write(
            &config,
            r#"
            [[policy.finding_filters]]
            exclude = ["test_removed"]
            signal_names = ["host"]
        "#,
        )
        .unwrap();
        assert_eq!(run_command(&cli).exit_code, 1);
    }

    #[test]
    fn test_registry_check_exit_code() {
        let cli = Cli {
            debug: 0,
            quiet: false,
            future: false,
            allow_git_credentials: false,
            config: None,
            vdir_max_size: None,
            vdir_max_archive_files: None,
            command: Some(Commands::Registry(RegistryCommand {
                command: RegistrySubCommand::Check(RegistryCheckArgs {
                    registry: RegistryArgs {
                        registry: Some(VirtualDirectoryPath::LocalFolder {
                            path: "crates/weaver_codegen_test/semconv_registry/".to_owned(),
                        }),
                        ..Default::default()
                    },
                    baseline_registry: None,
                    cue_file: None,
                    cue_local_event_check: false,
                    cue_local_metric_brief_policy: false,
                    cue_authoring_enum_file: None,
                    cue_authoring_policy_file: None,
                    cue_v1_directory: false,
                    cue_v1_recursive: false,
                    cue_v1_source_archive: None,
                    cue_v1_event_body_preview: None,
                    cue_policy_file: None,
                    cue_policy_profile: None,
                    cue_baseline_file: None,
                    policy: PolicyArgs {
                        skip_policies: Some(true),
                        ..Default::default()
                    },
                    diagnostic: Default::default(),
                }),
            })),
        };

        let exit_directive = run_command(&cli);
        // The command should succeed.
        assert_eq!(exit_directive.exit_code, 0);

        // Now, let's run the command again with the policy checks enabled.
        let cli = Cli {
            debug: 0,
            quiet: false,
            future: false,
            allow_git_credentials: false,
            config: None,
            vdir_max_size: None,
            vdir_max_archive_files: None,
            command: Some(Commands::Registry(RegistryCommand {
                command: RegistrySubCommand::Check(RegistryCheckArgs {
                    registry: RegistryArgs {
                        registry: Some(VirtualDirectoryPath::LocalFolder {
                            path: "crates/weaver_codegen_test/semconv_registry/".to_owned(),
                        }),
                        ..Default::default()
                    },
                    baseline_registry: None,
                    cue_file: None,
                    cue_local_event_check: false,
                    cue_local_metric_brief_policy: false,
                    cue_authoring_enum_file: None,
                    cue_authoring_policy_file: None,
                    cue_v1_directory: false,
                    cue_v1_recursive: false,
                    cue_v1_source_archive: None,
                    cue_v1_event_body_preview: None,
                    cue_policy_file: None,
                    cue_policy_profile: None,
                    cue_baseline_file: None,
                    policy: PolicyArgs {
                        ..Default::default()
                    },
                    diagnostic: Default::default(),
                }),
            })),
        };

        let exit_directive = run_command(&cli);
        // The command should exit with an error code.
        assert_eq!(exit_directive.exit_code, 1);
    }

    #[cfg(feature = "legacy-rego")]
    #[test]
    fn test_semconv_registry() {
        let registry_cmd = RegistryCommand {
            command: RegistrySubCommand::Check(RegistryCheckArgs {
                registry: RegistryArgs {
                    registry: Some(VirtualDirectoryPath::LocalFolder {
                        path: "crates/weaver_codegen_test/semconv_registry/".to_owned(),
                    }),
                    ..Default::default()
                },
                baseline_registry: None,
                cue_file: None,
                cue_local_event_check: false,
                cue_local_metric_brief_policy: false,
                cue_authoring_enum_file: None,
                cue_authoring_policy_file: None,
                cue_v1_directory: false,
                cue_v1_recursive: false,
                cue_v1_source_archive: None,
                cue_v1_event_body_preview: None,
                cue_policy_file: None,
                cue_policy_profile: None,
                cue_baseline_file: None,
                policy: PolicyArgs {
                    ..Default::default()
                },
                diagnostic: Default::default(),
            }),
        };

        let cmd_result =
            semconv_registry(&registry_cmd, None, &VirtualDirectoryLoader::new(), false);
        // Violations should be observed.
        assert!(cmd_result.command_result.is_err());
        if let Err(diag_msgs) = cmd_result.command_result {
            assert!(!diag_msgs.is_empty());
            assert_eq!(
                diag_msgs.len(),
                2 /* legacy template examples format */
                + 3 /* missing stability on enum members */
                + 13 /* before resolution */
                + 3 /* metric after resolution */
                + 9 /* http after resolution */
                + 1 /* deprecated string note */
            );
        }
    }

    #[cfg(feature = "legacy-rego")]
    #[test]
    fn test_v2_policies() {
        let registry_cmd = RegistryCommand {
            command: RegistrySubCommand::Check(RegistryCheckArgs {
                registry: RegistryArgs {
                    registry: Some(VirtualDirectoryPath::LocalFolder {
                        path: "tests/v2_check/".to_owned(),
                    }),
                    v2: Some(true),
                    ..Default::default()
                },
                baseline_registry: None,
                cue_file: None,
                cue_local_event_check: false,
                cue_local_metric_brief_policy: false,
                cue_authoring_enum_file: None,
                cue_authoring_policy_file: None,
                cue_v1_directory: false,
                cue_v1_recursive: false,
                cue_v1_source_archive: None,
                cue_v1_event_body_preview: None,
                cue_policy_file: None,
                cue_policy_profile: None,
                cue_baseline_file: None,
                policy: PolicyArgs {
                    display_policy_coverage: Some(true),
                    ..Default::default()
                },
                diagnostic: Default::default(),
            }),
        };
        let cmd_result =
            semconv_registry(&registry_cmd, None, &VirtualDirectoryLoader::new(), false);
        // V2 Violations should be observed.
        assert!(cmd_result.command_result.is_err());
        if let Err(diag_msgs) = cmd_result.command_result {
            assert!(!diag_msgs.is_empty());
            assert!(diag_msgs
                .clone()
                .into_inner()
                .iter()
                .any(|msg| format!("{msg:?}").contains("invalid_metric_attr")));
            assert_eq!(
                diag_msgs.len(),
                1 /* Unstable file version */
                + 1 /* post-resolution metric error */
            );
        }
    }

    /// A policy reads an entity definition through the `semconv` rego library:
    /// `entity_refs` walks the association tree, and `lookup_entity` follows the
    /// leaf into the dependency that defines the entity.
    #[cfg(feature = "legacy-rego")]
    #[test]
    fn test_v2_entity_association_policies() {
        let registry_cmd = RegistryCommand {
            command: RegistrySubCommand::Check(RegistryCheckArgs {
                registry: RegistryArgs {
                    registry: Some(VirtualDirectoryPath::LocalFolder {
                        path: "tests/v2_check_entities/main".to_owned(),
                    }),
                    v2: Some(true),
                    ..Default::default()
                },
                baseline_registry: None,
                cue_file: None,
                cue_local_event_check: false,
                cue_local_metric_brief_policy: false,
                cue_authoring_enum_file: None,
                cue_authoring_policy_file: None,
                cue_v1_directory: false,
                cue_v1_recursive: false,
                cue_v1_source_archive: None,
                cue_v1_event_body_preview: None,
                cue_policy_file: None,
                cue_policy_profile: None,
                cue_baseline_file: None,
                policy: PolicyArgs {
                    ..Default::default()
                },
                diagnostic: Default::default(),
            }),
        };
        let cmd_result =
            semconv_registry(&registry_cmd, None, &VirtualDirectoryLoader::new(), false);
        assert!(cmd_result.command_result.is_err());
        if let Err(diag_msgs) = cmd_result.command_result {
            // The metric names two entities of the dependency. Only `host` is
            // unstable, so the stable one raises nothing.
            let messages = format!("{diag_msgs:?}");
            assert!(
                messages.contains("unstable_entity_association"),
                "expected the entity finding, got: {messages}"
            );
            assert!(
                messages.contains("entity 'host', which is 'development'"),
                "expected the finding to name the entity, got: {messages}"
            );
            assert_eq!(
                diag_msgs.len(),
                2 /* Unstable file version, one per registry */
                + 1 /* the unstable entity association */
            );
        }
    }

    #[cfg(feature = "legacy-rego")]
    #[test]
    fn test_v2_baseline_policies() {
        let registry_cmd = RegistryCommand {
            command: RegistrySubCommand::Check(RegistryCheckArgs {
                registry: RegistryArgs {
                    registry: Some(VirtualDirectoryPath::LocalFolder {
                        path: "tests/v2_check_baseline/next/".to_owned(),
                    }),
                    v2: Some(true),
                    ..Default::default()
                },
                cue_file: None,
                cue_local_event_check: false,
                cue_local_metric_brief_policy: false,
                cue_authoring_enum_file: None,
                cue_authoring_policy_file: None,
                cue_v1_directory: false,
                cue_v1_recursive: false,
                cue_v1_source_archive: None,
                cue_v1_event_body_preview: None,
                cue_policy_file: None,
                cue_policy_profile: None,
                cue_baseline_file: None,
                baseline_registry: Some(VirtualDirectoryPath::LocalFolder {
                    path: "tests/v2_check_baseline/base".to_owned(),
                }),
                policy: PolicyArgs {
                    ..Default::default()
                },
                diagnostic: Default::default(),
            }),
        };
        let cmd_result =
            semconv_registry(&registry_cmd, None, &VirtualDirectoryLoader::new(), false);
        // V2 Violations should be observed.
        assert!(cmd_result.command_result.is_err());
        if let Err(diag_msgs) = cmd_result.command_result {
            assert!(!diag_msgs.is_empty());
            assert!(diag_msgs.clone().into_inner().iter().any(|msg| {
                format!("{msg:?}").contains("cannot change required/recommended attributes")
            }));
            assert_eq!(
                diag_msgs.len(),
                1 /* Unstable file version */
                + 1 /* baseline error checking */
            );
        }
    }

    #[cfg(feature = "legacy-rego")]
    #[test]
    fn test_v2_before_resolution_policies() {
        let registry_cmd = RegistryCommand {
            command: RegistrySubCommand::Check(RegistryCheckArgs {
                registry: RegistryArgs {
                    registry: Some(VirtualDirectoryPath::LocalFolder {
                        path: "tests/v2_check_before_resolution/".to_owned(),
                    }),
                    v2: Some(true),
                    ..Default::default()
                },
                baseline_registry: None,
                cue_file: None,
                cue_local_event_check: false,
                cue_local_metric_brief_policy: false,
                cue_authoring_enum_file: None,
                cue_authoring_policy_file: None,
                cue_v1_directory: false,
                cue_v1_recursive: false,
                cue_v1_source_archive: None,
                cue_v1_event_body_preview: None,
                cue_policy_file: None,
                cue_policy_profile: None,
                cue_baseline_file: None,
                policy: PolicyArgs {
                    ..Default::default()
                },
                diagnostic: Default::default(),
            }),
        };
        let cmd_result =
            semconv_registry(&registry_cmd, None, &VirtualDirectoryLoader::new(), false);
        // V2 should warn about before_resolution.
        assert!(cmd_result.command_result.is_err());
        if let Err(diag_msgs) = cmd_result.command_result {
            assert!(!diag_msgs.is_empty());
            assert!(diag_msgs
                .clone()
                .into_inner()
                .iter()
                .any(|msg| format!("{msg:?}").contains("is unsupported with V2")));
            assert_eq!(
                diag_msgs.len(),
                1 /* Unstable file version */
                + 1 /* before_resolution warning */
            );
        }
    }

    #[test]
    fn test_v2_entity_refinement_without_identity() {
        let registry_cmd = RegistryCommand {
            command: RegistrySubCommand::Check(RegistryCheckArgs {
                registry: RegistryArgs {
                    registry: Some(VirtualDirectoryPath::LocalFolder {
                        path: "crates/weaver_resolver/data/registry-test-v2-9-identity-refinement-no-identity/registry".to_owned(),
                    }),
                    v2: Some(true),
                    ..Default::default()
                },
                baseline_registry: None,
                cue_file: None,
                    cue_local_event_check: false,
                    cue_local_metric_brief_policy: false,
                    cue_authoring_enum_file: None,
                    cue_authoring_policy_file: None,
                    cue_v1_directory: false,
                    cue_v1_recursive: false,
                    cue_v1_source_archive: None,
                    cue_v1_event_body_preview: None,
                cue_policy_file: None,
                cue_policy_profile: None,
                    cue_baseline_file: None,
                policy: PolicyArgs {
                    skip_policies: Some(true),
                    ..Default::default()
                },
                diagnostic: Default::default(),
            }),
        };
        let cmd_result =
            semconv_registry(&registry_cmd, None, &VirtualDirectoryLoader::new(), false);
        assert!(cmd_result.command_result.is_err());
        if let Err(diag_msgs) = cmd_result.command_result {
            let messages = format!("{diag_msgs:?}");
            assert!(
                messages.contains("Entity refinement `tiny.legacy.refined` cannot refine `entity.tiny.legacy`: `entity.tiny.legacy` does not declare any `identity` attributes and is not valid under the v2 schema"),
                "expected refinement without identity error, got: {messages}"
            );
        }
    }
}
