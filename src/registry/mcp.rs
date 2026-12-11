// SPDX-License-Identifier: Apache-2.0

//! MCP server subcommand for the registry.
//!
//! This module provides the `weaver registry mcp` subcommand that runs an MCP
//! (Model Context Protocol) server exposing the semantic conventions registry
//! to LLMs.

mod exact;

use std::path::PathBuf;
use std::str::FromStr;
use std::sync::Arc;

use clap::Args;
use log::info;

use crate::registry::cue::{
    cue_error, forge_dependency_free_package, guard_cue_inputs, load_dependency_free_package,
};
use crate::registry::{load_config, resolve_advice_policies, RegistryArgs};
use crate::weaver::{Error, Resolved, WeaverEngine};
use crate::{DiagnosticArgs, ExitDirectives};
use weaver_common::diagnostic::DiagnosticMessages;
use weaver_common::vdir::{VirtualDirectoryLoader, VirtualDirectoryPath};
use weaver_config::{
    EffectivePolicyConfig, EffectiveRegistryConfig, EffectiveResolveConfig, WeaverCommand,
    WeaverConfig,
};
use weaver_forge::v2::registry::ForgeResolvedRegistry;
use weaver_macros::weaver_command;
use weaver_mcp::{McpConfig as ServerConfig, McpError, RegistryLoader, WeaverMcpService};

/// Expose a semantic convention registry over the Model Context Protocol (MCP).
#[weaver_command(section = "mcp", no_policy)]
#[derive(Debug, Args, WeaverCommand)]
pub struct RegistryMcpArgs {
    /// Registry arguments.
    #[command(flatten)]
    #[shared(registry)]
    pub registry: RegistryArgs,

    /// Standalone local CUE registry source for read-only browsing (repeat for multiple files).
    #[arg(long, conflicts_with = "registry")]
    #[config]
    pub cue_file: Option<Vec<PathBuf>>,

    /// Explicit bounded native MCP advice from a standalone local CUE file.
    #[arg(long)]
    cue_advice_policy_file: Option<PathBuf>,

    /// Optional exact-key JSON denylist for bounded native MCP advice.
    #[arg(long, requires = "cue_advice_policy_file")]
    cue_advice_data_file: Option<PathBuf>,

    /// Diagnostic arguments.
    #[command(flatten)]
    #[shared(diagnostic)]
    pub diagnostic: DiagnosticArgs,

    /// Advice policies file, directory or virtual directory. Set this to override the default policies; `builtin://otel.rego` adds them back. Can be specified multiple times.
    #[arg(long)]
    #[config]
    pub advice_policies: Option<Vec<VirtualDirectoryPath>>,

    /// Advice preprocessor. A jq script to preprocess the registry data before passing to rego.
    #[arg(long)]
    #[config]
    pub advice_preprocessor: Option<PathBuf>,

    /// Virtual directory, file, or glob pattern pointing to additional JSON/YAML files to load into OPA rego data.
    /// Files are nested in OPA data using their relative path inside the glob base directory (e.g. schemas/user.json is loaded at data.user).
    #[arg(long)]
    #[config]
    pub advice_data: Option<VirtualDirectoryPath>,
}

/// Resolves registries with the command's effective registry, policy, resolution and loader settings.
struct CliRegistryLoader {
    registry: EffectiveRegistryConfig,
    policy: EffectivePolicyConfig,
    resolve: EffectiveResolveConfig,
    vdir_loader: VirtualDirectoryLoader,
}

impl CliRegistryLoader {
    /// Loads and resolves the registry at `path` as a v2 template registry.
    fn resolve(&self, path: &VirtualDirectoryPath) -> Result<ForgeResolvedRegistry, Error> {
        let registry_config = EffectiveRegistryConfig {
            registry: path.clone(),
            ..self.registry.clone()
        };
        let weaver = WeaverEngine::new(
            &registry_config,
            &self.policy,
            &self.resolve,
            &self.vdir_loader,
        );
        let mut diag_msgs = DiagnosticMessages::empty();
        let resolved_v2 = match weaver.load_and_resolve_main(&mut diag_msgs)? {
            Resolved::V1(v) => v.try_into()?,
            Resolved::V2(v) => v,
        };
        Ok(resolved_v2.into_template_schema())
    }
}

impl RegistryLoader for CliRegistryLoader {
    fn load(&self, source: &str) -> Result<ForgeResolvedRegistry, McpError> {
        let path = VirtualDirectoryPath::from_str(source)
            .map_err(|e| McpError::new(format!("Invalid registry path: {e}")))?;
        self.resolve(&path)
            .map_err(|e| McpError::new(e.to_string()))
    }
}

/// Run the MCP server for the semantic convention registry.
pub(crate) fn command(
    args: &RegistryMcpArgs,
    cfg: Option<&WeaverConfig>,
    vdir_loader: &VirtualDirectoryLoader,
) -> Result<ExitDirectives, DiagnosticMessages> {
    let mut cmd_config = load_config(args, cfg)?;
    if args.cue_advice_policy_file.is_some() && args.cue_file.is_none() {
        return Err(cue_error(
            "bounded CUE MCP advice requires explicit --cue-file",
        ));
    }
    // The legacy server advertises a live_check tool that initializes Rego per
    // request. Refuse the whole legacy mode instead of deferring a broken tool
    // to its first request. Read-only CUE MCP explicitly omits that tool.
    if cmd_config.config.cue_file.is_none() && !cfg!(feature = "legacy-rego") {
        return Err(crate::registry::Error::Config {
            error: "Legacy MCP live-check advice requires the legacy-rego build feature; \
                    use read-only CUE MCP or a build with legacy-rego."
                .to_owned(),
        }
        .into());
    }
    if cmd_config.config.advice_preprocessor.is_some() {
        weaver_forge::require_jq()?;
    }
    info!("Loading semantic convention registry for MCP server");
    // Always produces V2 output.
    cmd_config.registry.v2 = true;

    if let Some(files) = &cmd_config.config.cue_file {
        guard_cue_inputs(files, cmd_config.registry.v2, &args.registry, cfg)?;
        if cmd_config.registry.follow_symlinks
            || cmd_config.registry.include_unreferenced
            || !cmd_config.resolve.schema_url_overrides.is_empty()
        {
            return Err(cue_error(
                "CUE MCP does not accept legacy resolution options",
            ));
        }
        if cmd_config.config.advice_policies.is_some()
            || cmd_config.config.advice_data.is_some()
            || cmd_config.config.advice_preprocessor.is_some()
            || cfg.is_some_and(|cfg| {
                cfg.policy.paths.is_some()
                    || cfg.policy.finding_filters.is_some()
                    || cfg.policy.timeout.is_some()
                    || cfg.policy.display_policy_coverage == Some(true)
            })
        {
            return Err(cue_error(
                "CUE MCP does not accept legacy advice or registry policy options",
            ));
        }
        if args.diagnostic.to_effective(cfg).diagnostic_stdout {
            return Err(cue_error("CUE MCP requires diagnostics on stderr"));
        }
        if let Some(policy) = args.cue_advice_policy_file.as_deref() {
            let exact::ExactRegistry {
                registry,
                plan,
                warnings,
            } = exact::load(files, policy, args.cue_advice_data_file.as_deref())?;
            let source = registry.schema_url.to_string();
            let service = WeaverMcpService::new(source, registry, ServerConfig::default())
                .with_cue_advice(plan);
            weaver_mcp::run(service).map_err(DiagnosticMessages::from_error)?;
            return Ok(ExitDirectives {
                exit_code: 0,
                warnings,
            });
        }
        let (wire, warnings) = load_dependency_free_package(files, None, "MCP")?;
        let registry = forge_dependency_free_package(wire)?;
        let source = registry.schema_url.to_string();
        let service =
            WeaverMcpService::new(source, registry, ServerConfig::default()).with_read_only_tools();
        weaver_mcp::run(service).map_err(DiagnosticMessages::from_error)?;
        return Ok(ExitDirectives {
            exit_code: 0,
            warnings,
        });
    }

    let loader = CliRegistryLoader {
        registry: cmd_config.registry,
        policy: cmd_config.policy,
        resolve: cmd_config.resolve,
        vdir_loader: vdir_loader.clone(),
    };
    let source = loader.registry.registry.to_string();
    let forge_registry = loader.resolve(&loader.registry.registry)?;

    info!("Starting MCP server (communicating over stdio)");
    info!("The server will run until stdin is closed.");

    // Build MCP config from effective config, resolving virtual directories upfront
    let (advice_policies, _advice_policies_dirs) = resolve_advice_policies(
        cmd_config
            .config
            .advice_policies
            .as_deref()
            .unwrap_or_default(),
        vdir_loader,
    )?;

    let advice_data_dir = vdir_loader
        .open_opt(cmd_config.config.advice_data.as_ref())
        .map_err(DiagnosticMessages::from_error)?;

    let mcp_config = ServerConfig {
        advice_policies,
        advice_data: advice_data_dir
            .as_ref()
            .map(|v| v.path_str().map(ToOwned::to_owned))
            .transpose()
            .map_err(DiagnosticMessages::from_error)?,
        advice_preprocessor: cmd_config.config.advice_preprocessor,
    };

    let service = WeaverMcpService::new(source, forge_registry, mcp_config)
        .with_registry_loader(Arc::new(loader));
    weaver_mcp::run(service).map_err(DiagnosticMessages::from_error)?;

    Ok(ExitDirectives {
        exit_code: 0,
        warnings: None,
    })
}

#[cfg(test)]
mod tests {
    use crate::registry::mcp::RegistryMcpArgs;

    #[test]
    fn test_config_cli_consistency() {
        use crate::registry::tests::assert_config_cli_consistency;
        assert_config_cli_consistency::<RegistryMcpArgs>();
    }

    #[cfg(not(feature = "legacy-rego"))]
    #[test]
    fn mcp_without_rego_refuses_legacy_mode_before_reading_source() {
        use crate::cli::{Cli, Commands};
        use crate::registry::{RegistryCommand, RegistrySubCommand};
        use clap::Parser;
        use weaver_common::vdir::VirtualDirectoryLoader;

        let cli = Cli::try_parse_from(["weaver", "registry", "mcp", "-r", "/path/does/not/exist"])
            .expect("parse legacy MCP");
        let Some(Commands::Registry(RegistryCommand {
            command: RegistrySubCommand::Mcp(args),
        })) = cli.command
        else {
            panic!("expected MCP command");
        };
        let diag = super::command(&args, None, &VirtualDirectoryLoader::new())
            .err()
            .expect("legacy MCP should fail before opening source or starting the server");
        let rendered = format!("{diag:?}");
        assert!(
            rendered.contains("Legacy MCP live-check advice requires the legacy-rego"),
            "{rendered}"
        );
    }
}
