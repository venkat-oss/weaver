// SPDX-License-Identifier: Apache-2.0

//! Resolve a semantic convention registry.

use std::path::PathBuf;

use clap::Args;

use log::info;
use miette::Diagnostic;
use weaver_common::diagnostic::{is_future_mode_enabled, DiagnosticMessages};
#[cfg(feature = "legacy-jinja")]
use weaver_forge::config::Params;
use weaver_forge::{OutputProcessor, OutputTarget};

use crate::registry::cue::{
    cue_error, forge_dependency_free_package, guard_cue_registry, load_dependency_free_package,
};
use crate::registry::{PolicyArgs, RegistryArgs};
use crate::weaver::WeaverEngine;
use crate::{DiagnosticArgs, ExitDirectives};
use weaver_common::vdir::VirtualDirectoryLoader;
use weaver_config::{
    EffectivePolicyConfig, EffectiveRegistryConfig, EffectiveResolveConfig, WeaverConfig,
};

#[derive(thiserror::Error, Debug, serde::Serialize, Diagnostic)]
enum Error {
    #[error("The 'weaver registry resolve' command is deprecated and will be removed in a future version. Please use 'weaver registry generate' or 'weaver registry package' instead.")]
    Deprecated,
}

/// Parameters for the `registry resolve` sub-command
#[derive(Debug, Args)]
pub struct RegistryResolveArgs {
    /// Parameters to specify the semantic convention registry
    #[command(flatten)]
    registry: RegistryArgs,

    /// Standalone CUE registry source (repeat for multiple files).
    #[arg(long, conflicts_with = "registry")]
    cue_file: Option<Vec<PathBuf>>,

    /// CUE policy to enforce before output.
    #[arg(long)]
    cue_policy_file: Option<PathBuf>,

    /// Flag to indicate if lineage information should be included in the
    /// resolved schema (not yet implemented)
    #[arg(long, default_value = "false")]
    lineage: bool,

    /// Output file to write the resolved schema to
    /// If not specified, the resolved schema is printed to stdout
    #[arg(short, long)]
    output: Option<PathBuf>,

    /// Output format for the resolved schema
    /// Supported formats: yaml, json, jsonl, mute
    /// Default format: yaml
    /// Example: `--format json`
    #[arg(short, long, default_value = "yaml")]
    format: String,

    /// Policy parameters
    #[command(flatten)]
    policy: PolicyArgs,

    /// Parameters to specify the diagnostic format.
    #[command(flatten)]
    pub diagnostic: DiagnosticArgs,
}

fn resolve_cue(
    args: &RegistryResolveArgs,
    files: &[PathBuf],
    registry: &EffectiveRegistryConfig,
    policy: &EffectivePolicyConfig,
    resolve: &EffectiveResolveConfig,
    cfg: Option<&WeaverConfig>,
) -> Result<ExitDirectives, DiagnosticMessages> {
    let cue_policy = args.cue_policy_file.as_deref();
    guard_cue_registry(
        files,
        cue_policy,
        registry.v2,
        policy,
        &args.registry,
        &args.policy,
        cfg,
    )?;
    let format = args.format.to_ascii_lowercase();
    if !matches!(format.as_str(), "yaml" | "json" | "jsonl" | "mute") {
        return Err(cue_error(
            "CUE resolve only accepts yaml, json, jsonl, or mute output",
        ));
    }
    if args.lineage {
        return Err(cue_error("CUE resolve does not support --lineage"));
    }
    if registry.follow_symlinks
        || registry.include_unreferenced
        || !resolve.schema_url_overrides.is_empty()
    {
        return Err(cue_error(
            "CUE resolve does not accept legacy resolution options",
        ));
    }
    if args.policy.policies.is_some()
        || args.policy.policy_timeout.is_some()
        || policy.display_policy_coverage
        || cfg.is_some_and(|cfg| {
            cfg.policy.paths.is_some()
                || cfg.policy.timeout.is_some()
                || cfg.policy.finding_filters.is_some()
        })
    {
        return Err(cue_error(
            "CUE resolve does not accept legacy registry policy options",
        ));
    }

    // Resolve and enforce CUE policies before creating any output artifact.
    let (wire, warnings) = load_dependency_free_package(files, cue_policy, "resolve")?;
    let registry = forge_dependency_free_package(wire)?;
    let target = OutputTarget::from_optional_file(args.output.as_ref());
    let mut output = OutputProcessor::new_builtin(&format, "resolved_registry", target)?;
    output.generate(&registry)?;
    Ok(ExitDirectives {
        exit_code: 0,
        warnings,
    })
}

/// Resolve a semantic convention registry and write the resolved schema to a
/// file or print it to stdout.
pub(crate) fn command(
    args: &RegistryResolveArgs,
    cfg: Option<&WeaverConfig>,
    vdir_loader: &VirtualDirectoryLoader,
) -> Result<ExitDirectives, DiagnosticMessages> {
    // Display deprecation warning
    if is_future_mode_enabled() {
        return Err(DiagnosticMessages::from_error(Error::Deprecated));
    }

    log::warn!("The 'weaver registry resolve' command is deprecated and will be removed in a future version.");
    log::warn!("Please use 'weaver registry generate' or 'weaver registry package' instead.");

    let mut registry = EffectiveRegistryConfig::default();
    if let Some(wc) = cfg {
        registry.layer_config(&wc.registry);
    }
    args.registry.apply_to(&mut registry);

    let mut policy = EffectivePolicyConfig::default();
    if let Some(wc) = cfg {
        policy.layer_config(&wc.policy);
    }
    args.policy.apply_to(&mut policy);

    let mut resolve = EffectiveResolveConfig::default();
    if let Some(wc) = cfg {
        resolve.layer_config(&wc.resolve);
    }

    if let Some(files) = &args.cue_file {
        return resolve_cue(args, files, &registry, &policy, &resolve, cfg);
    }
    if args.cue_policy_file.is_some() {
        return Err(cue_error("--cue-policy-file requires CUE registry files"));
    }

    let target = OutputTarget::from_optional_file(args.output.as_ref());
    // In the restricted build, fail before discovering or reading the registry
    // if the requested format cannot be produced without a template engine.
    // Constructing a built-in writer has no filesystem effects.
    #[cfg(not(feature = "legacy-jinja"))]
    let mut output = OutputProcessor::new_builtin(&args.format, "resolved_registry", target)?;

    info!("Resolving registry `{}`", registry.registry);
    let mut diag_msgs = DiagnosticMessages::empty();
    let weaver = WeaverEngine::new(&registry, &policy, &resolve, vdir_loader);
    let resolved = weaver.load_and_resolve_main(&mut diag_msgs)?;

    // Keep source-first diagnostics for legacy builds.
    #[cfg(feature = "legacy-jinja")]
    let mut output = OutputProcessor::new(
        &args.format,
        "resolved_registry",
        None,
        None,
        target,
        Params::default(),
    )
    .map_err(DiagnosticMessages::from)?;

    resolved.check_after_resolution_policy(&mut diag_msgs)?;
    match &resolved {
        crate::weaver::Resolved::V1(v) => output.generate(v.template_schema()),
        crate::weaver::Resolved::V2(v) => output.generate(v.template_schema()),
    }
    .map_err(DiagnosticMessages::from)?;

    if !diag_msgs.is_empty() {
        return Err(diag_msgs);
    }

    Ok(ExitDirectives {
        exit_code: 0,
        warnings: None,
    })
}

#[cfg(test)]
mod tests {
    use crate::cli::{Cli, Commands};
    use crate::registry::resolve::RegistryResolveArgs;
    use crate::registry::{PolicyArgs, RegistryArgs, RegistryCommand, RegistrySubCommand};
    use crate::run_command;
    use weaver_common::vdir::VirtualDirectoryPath;

    #[test]
    fn test_registry_resolve() {
        let cli = Cli {
            debug: 0,
            quiet: false,
            future: false,
            allow_git_credentials: false,
            config: None,
            vdir_max_size: None,
            vdir_max_archive_files: None,
            command: Some(Commands::Registry(RegistryCommand {
                command: RegistrySubCommand::Resolve(RegistryResolveArgs {
                    registry: RegistryArgs {
                        registry: Some(VirtualDirectoryPath::LocalFolder {
                            path: "crates/weaver_codegen_test/semconv_registry/".to_owned(),
                        }),
                        ..Default::default()
                    },
                    cue_file: None,
                    cue_policy_file: None,
                    lineage: true,
                    output: None,
                    format: "yaml".to_owned(),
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
                command: RegistrySubCommand::Resolve(RegistryResolveArgs {
                    registry: RegistryArgs {
                        registry: Some(VirtualDirectoryPath::LocalFolder {
                            path: "crates/weaver_codegen_test/semconv_registry/".to_owned(),
                        }),
                        ..Default::default()
                    },
                    cue_file: None,
                    cue_policy_file: None,
                    lineage: true,
                    output: None,
                    format: "json".to_owned(),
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
}
