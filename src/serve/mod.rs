// SPDX-License-Identifier: Apache-2.0

//! Web API server for registry search, schema browsing, and more.

use std::net::SocketAddr;
use std::path::PathBuf;

use clap::Args;
use log::info;
use weaver_common::diagnostic::DiagnosticMessages;

use crate::registry::cue::{
    cue_error, forge_dependency_free_package, guard_cue_registry, CueRegistry,
};
use crate::registry::{load_config, PolicyArgs, RegistryArgs};
use crate::{CmdResult, DiagnosticArgs, ExitDirectives};
use weaver_common::vdir::VirtualDirectoryLoader;
use weaver_config::{WeaverCommand, WeaverConfig};
use weaver_macros::weaver_command;
use weaver_resolved_schema::v2::ResolvedTelemetrySchema;

mod caller_views;
mod handlers;
mod server;
mod types;
// The dedicated stats-only entry point never parses the ordinary serve CLI.
// Keep its asset-free build distinct from all ordinary and legacy profiles.
#[cfg(not(all(
    feature = "paired-local-v2-stats-native-only",
    not(any(
        feature = "legacy-jinja",
        feature = "legacy-jq",
        feature = "legacy-rego"
    )),
    target_os = "linux",
    target_arch = "x86_64",
    target_env = "gnu"
)))]
mod ui;

use server::{run_server, ServeMode};

/// Serve a resolved registry over a local HTTP API for browsing and search.
#[weaver_command(section = "serve")]
#[derive(Debug, Args, WeaverCommand)]
pub struct ServeCommand {
    /// Parameters to specify the semantic convention registry.
    #[command(flatten)]
    #[shared(registry)]
    pub registry: RegistryArgs,

    /// Standalone CUE registry source for local read-only browsing (repeat for multiple files).
    #[arg(long, conflicts_with = "registry")]
    #[config]
    pub cue_file: Option<Vec<PathBuf>>,

    /// CUE policy to enforce before serving the registry.
    #[arg(long)]
    #[config]
    pub cue_policy_file: Option<PathBuf>,

    /// Local declarative named projections, evaluated once for CUE serve.
    #[arg(long)]
    #[config]
    pub cue_view_file: Option<PathBuf>,

    /// Parameters to specify the policy engine.
    #[command(flatten)]
    #[shared(policy)]
    pub policy: PolicyArgs,

    /// Address to bind the server to.
    #[arg(long)]
    #[config(default = "127.0.0.1:8080")]
    pub bind: Option<SocketAddr>,

    /// Allowed CORS origins (comma-separated). Use '*' for any origin.
    /// If not specified, CORS is disabled (same-origin only).
    #[arg(long)]
    #[config]
    pub cors_origins: Option<String>,

    /// Parameters to specify the diagnostic format.
    #[command(flatten)]
    #[shared(diagnostic)]
    pub diagnostic: DiagnosticArgs,
}

#[derive(serde::Deserialize)]
struct CueServeSnapshot {
    wire: ResolvedTelemetrySchema,
    projections: types::BrowseProjections,
}

/// Execute the `weaver serve` command.
pub fn command(
    args: &ServeCommand,
    cfg: Option<&WeaverConfig>,
    vdir_loader: &VirtualDirectoryLoader,
) -> CmdResult {
    CmdResult::new(
        run_serve(args, cfg, vdir_loader),
        args.diagnostic.to_effective(cfg),
    )
}

fn run_serve(
    args: &ServeCommand,
    cfg: Option<&WeaverConfig>,
    vdir_loader: &VirtualDirectoryLoader,
) -> Result<ExitDirectives, DiagnosticMessages> {
    let mut cmd_config = load_config(args, cfg)?;
    // Always produces V2 output.
    cmd_config.registry.v2 = true;
    let cue_policy = cmd_config.config.cue_policy_file.as_deref();
    let cue_views = cmd_config.config.cue_view_file.as_deref();
    let bind = cmd_config.config.bind;
    let cors_origins = cmd_config.config.cors_origins.as_deref();

    let (forge_registry, stats, diag_msgs, mode) = if let Some(files) = &cmd_config.config.cue_file
    {
        guard_cue_registry(
            files,
            cue_policy,
            cmd_config.registry.v2,
            &cmd_config.policy,
            &args.registry,
            &args.policy,
            cfg,
        )?;
        if !bind.ip().is_loopback() || cors_origins.is_some() {
            return Err(cue_error(
                "CUE serve requires a loopback bind and same-origin access",
            ));
        }
        if cmd_config.registry.follow_symlinks
            || cmd_config.registry.include_unreferenced
            || !cmd_config.resolve.schema_url_overrides.is_empty()
        {
            return Err(cue_error(
                "CUE serve does not accept legacy resolution options",
            ));
        }
        if args.policy.policies.is_some()
            || args.policy.policy_timeout.is_some()
            || cmd_config.policy.display_policy_coverage
            || cfg.is_some_and(|cfg| {
                cfg.policy.paths.is_some()
                    || cfg.policy.timeout.is_some()
                    || cfg.policy.finding_filters.is_some()
            })
        {
            return Err(cue_error(
                "CUE serve does not accept legacy registry policy options",
            ));
        }
        let projections = [
            ("package.cue", include_str!("../../cue-native/package.cue")),
            (
                "serve_browse.cue",
                include_str!("../../cue-native/serve-browse.cue"),
            ),
        ];
        let mut cue = if cue_views.is_some() {
            CueRegistry::snapshot_offline(files, cue_policy, &projections)?
        } else {
            CueRegistry::snapshot(files, cue_policy, &projections)?
        };
        let dependencies: Vec<String> = cue.export("resolvedRegistry.dependencies.closure")?;
        if !dependencies.is_empty() {
            return Err(cue_error(
                "CUE serve supports only registries without dependencies",
            ));
        }
        let warnings = cue.validate()?;
        let bytes = cue.export_raw("serveBrowseSnapshot", "json")?;
        let CueServeSnapshot {
            wire,
            mut projections,
        } = serde_json::from_slice(&bytes).map_err(cue_error)?;
        if cue_views.is_some() {
            projections.browse_snapshot_digest = Some(caller_views::browse_digest(&bytes)?);
        }
        drop(bytes);
        if let Some(path) = cue_views {
            let views = caller_views::prepare(&mut cue, path)?;
            // Both the catalog and individual responses come from the same
            // successful CUE view export. No parsing or evaluation on GET.
            let names: Vec<_> = views.keys().collect();
            projections.caller_view_catalog =
                Some(serde_json::to_vec(&names).map_err(cue_error)?.into());
            projections.caller_views = views;
        }
        let stats = wire.stats();
        let registry = forge_dependency_free_package(wire)?;
        (registry, stats, warnings, ServeMode::CueBrowse(projections))
    } else {
        if cue_policy.is_some() {
            return Err(cue_error("--cue-policy-file requires CUE registry files"));
        }
        if cue_views.is_some() {
            return Err(cue_error("--cue-view-file requires CUE registry files"));
        }
        info!("Loading registry from `{}`", cmd_config.registry.registry);
        let mut diagnostics = DiagnosticMessages::empty();
        let weaver = crate::weaver::WeaverEngine::new(
            &cmd_config.registry,
            &cmd_config.policy,
            &cmd_config.resolve,
            vdir_loader,
        );
        let resolved = weaver.load_and_resolve_main(&mut diagnostics)?;
        let resolved = match resolved {
            crate::weaver::Resolved::V1(v) => {
                v.try_into().map_err(DiagnosticMessages::from_error)?
            }
            crate::weaver::Resolved::V2(v) => v,
        };
        let stats = resolved.resolved_schema().stats();
        (
            resolved.into_template_schema(),
            stats,
            Some(diagnostics),
            ServeMode::Legacy,
        )
    };

    let stats_response = types::RegistryStatsResponse {
        schema_url: forge_registry.schema_url.to_string(),
        version: "v2",
        stats,
    };
    let stats_json = serde_json::to_string(&stats_response)
        .map_err(server::Error::from)
        .map_err(DiagnosticMessages::from_error)?;

    if let Some(diagnostics) = diag_msgs {
        diagnostics.log();
    }

    info!("Registry loaded successfully");
    info!(
        "Found {} attributes, {} metrics, {} spans, {} events, {} entities",
        forge_registry.registry.attributes.len(),
        forge_registry.registry.metrics.len(),
        forge_registry.registry.spans.len(),
        forge_registry.registry.events.len(),
        forge_registry.registry.entities.len(),
    );
    info!("Starting server on {bind}");

    // Run the async server using tokio runtime
    tokio::runtime::Runtime::new()
        .expect("Failed to create tokio runtime")
        .block_on(async { run_server(bind, forge_registry, stats_json, cors_origins, mode).await })
        .map_err(DiagnosticMessages::from_error)?;

    Ok(ExitDirectives {
        exit_code: 0,
        warnings: None,
    })
}

#[cfg(test)]
mod tests {
    // Note: serve is a top-level command, not a registry subcommand, so
    // assert_config_cli_consistency cannot be used directly — it looks up
    // subcommands under `registry`.
    // TODO: Extend the consistency helper to support top-level commands.
}
