// SPDX-License-Identifier: Apache-2.0

//! Compute stats on a semantic convention registry.

use crate::registry::cue::{cue_error, guard_cue_inputs, CueRegistry};
use crate::registry::{load_config, Error, RegistryArgs};
use crate::weaver::WeaverEngine;
use crate::{DiagnosticArgs, ExitDirectives};
use clap::Args;
#[cfg(feature = "legacy-jinja")]
use include_dir::{include_dir, Dir};
use log::info;
use serde::Serialize;
use std::fs;
use std::io::{self, Write};
use std::path::{Path, PathBuf};
#[cfg(not(feature = "legacy-jinja"))]
use std::process::Command;
use weaver_common::diagnostic::DiagnosticMessages;
use weaver_common::vdir::{VirtualDirectoryLoader, VirtualDirectoryPath};
use weaver_config::{WeaverCommand, WeaverConfig};
use weaver_forge::config::Params;
use weaver_forge::{OutputProcessor, OutputTarget};
use weaver_macros::weaver_command;

/// Embedded default stats templates.
#[cfg(feature = "legacy-jinja")]
static DEFAULT_STATS_TEMPLATES: Dir<'_> = include_dir!("defaults/stats_templates");

const STATS_PROJECTION: (&str, &str) = ("stats.cue", include_str!("../../cue-native/stats.cue"));

/// Compute and display statistics about a semantic convention registry.
#[weaver_command(section = "stats", no_policy)]
#[derive(Debug, Args, WeaverCommand)]
pub struct RegistryStatsArgs {
    /// Parameters to specify the semantic convention registry
    #[command(flatten)]
    #[shared(registry)]
    registry: RegistryArgs,

    /// Standalone CUE registry source (repeat for multiple files).
    #[arg(long, conflicts_with = "registry")]
    #[config]
    cue_file: Option<Vec<PathBuf>>,

    /// Report statistics for a flat local V2 YAML registry through CUE.
    /// Requires explicit -r, --v2 and --format json; stdout only, without policies.
    #[arg(long, conflicts_with_all = ["cue_file", "output", "templates"])]
    cue_local_directory: bool,

    /// Output format for the stats.
    /// Predefined formats are: text, json, yaml, jsonl, mute.
    #[arg(long)]
    #[config(default = "text")]
    format: Option<String>,

    /// Path to the directory where the stats templates are located.
    #[arg(long)]
    #[config(default = "stats_templates")]
    templates: Option<PathBuf>,

    /// Path to the directory where the generated artifacts will be saved.
    /// If not specified, the stats are printed to stdout.
    #[arg(short, long)]
    #[config]
    output: Option<PathBuf>,

    /// Parameters to specify the diagnostic format.
    #[command(flatten)]
    #[shared(diagnostic)]
    pub diagnostic: DiagnosticArgs,
}

/// Thin wrapper that adds a `version` field for the template to branch on.
/// The raw stats are flattened into the same JSON level via `#[serde(flatten)]`.
#[derive(Serialize)]
struct StatsContext<T> {
    version: &'static str,
    #[serde(flatten)]
    stats: T,
}

fn cue_stats(
    files: &[PathBuf],
    format: &str,
    output: Option<&Path>,
) -> Result<ExitDirectives, DiagnosticMessages> {
    let renderer = match format {
        "text" => Some(("statsText", "text", "stats.txt")),
        "json" => Some(("statsStructured", "json", "stats.json")),
        "yaml" => Some(("statsStructured", "yaml", "stats.yaml")),
        "jsonl" => Some(("statsJsonLine", "text", "stats.jsonl")),
        "mute" => None,
        _ => return Err(cue_error(format!("unsupported CUE stats format: {format}"))),
    };
    let cue = CueRegistry::snapshot(files, None, &[STATS_PROJECTION])?;
    let warnings = cue.validate()?;
    if let Some((expression, encoding, file_name)) = renderer {
        let bytes = cue.export_raw(expression, encoding)?;
        if let Some(dir) = output {
            fs::create_dir_all(dir).map_err(|e| Error::OutputWrite {
                path: dir.to_path_buf(),
                error: e.to_string(),
            })?;
            let path = dir.join(file_name);
            fs::File::create_new(&path)
                .and_then(|mut file| file.write_all(&bytes))
                .map_err(|e| Error::OutputWrite {
                    path,
                    error: e.to_string(),
                })?;
        } else {
            io::stdout().lock().write_all(&bytes).map_err(cue_error)?;
        }
    }
    Ok(ExitDirectives {
        exit_code: 0,
        warnings,
    })
}

#[cfg(not(feature = "legacy-jinja"))]
fn render_legacy_text(
    source: &str,
    stats: &impl Serialize,
    output: Option<&Path>,
) -> Result<(), DiagnosticMessages> {
    let stage = tempfile::tempdir().map_err(cue_error)?;
    let data = serde_json::to_vec(stats).map_err(cue_error)?;
    let model = stage.path().join("context.json");
    let renderer = stage.path().join("legacy_stats_text.cue");
    fs::write(&model, data).map_err(cue_error)?;
    fs::write(&renderer, source).map_err(cue_error)?;
    let rendered = Command::new("cue")
        .current_dir(stage.path())
        .env("CUE_REGISTRY", "none")
        .env("CUE_CACHE_DIR", stage.path().join("cue-cache"))
        .arg("export")
        .arg(renderer)
        .arg(model)
        .args(["-l", "context:", "-e", "statsText", "--out", "text"])
        .output()
        .map_err(|error| cue_error(format!("could not run CUE stats renderer: {error}")))?;
    if !rendered.status.success() {
        return Err(cue_error(format!(
            "CUE stats renderer failed: {}",
            String::from_utf8_lossy(&rendered.stderr).trim()
        )));
    }
    let Some(directory) = output else {
        return io::stdout()
            .lock()
            .write_all(&rendered.stdout)
            .map_err(cue_error);
    };
    // The stock renderer adds the final newline only for stdout.
    let bytes = rendered
        .stdout
        .strip_suffix(b"\n")
        .ok_or_else(|| cue_error("CUE stats renderer returned incomplete text"))?;
    fs::create_dir_all(directory).map_err(|e| Error::OutputWrite {
        path: directory.to_path_buf(),
        error: e.to_string(),
    })?;
    let file = directory.join("stats.txt");
    fs::write(&file, bytes).map_err(|e| Error::OutputWrite {
        path: file,
        error: e.to_string(),
    })?;
    Ok(())
}

/// Compute stats on a semantic convention registry.
pub(crate) fn command(
    args: &RegistryStatsArgs,
    cfg: Option<&WeaverConfig>,
    vdir_loader: &VirtualDirectoryLoader,
) -> Result<ExitDirectives, DiagnosticMessages> {
    let cmd_config = load_config(args, cfg)?;
    if args.cue_local_directory {
        let Some(VirtualDirectoryPath::LocalFolder { path }) = &args.registry.registry else {
            return Err(cue_error(
                "local CUE stats requires explicit -r with a flat local directory",
            ));
        };
        if args.registry.v2 != Some(true)
            || cmd_config.registry.follow_symlinks
            || cmd_config.registry.include_unreferenced
            || !cmd_config.resolve.schema_url_overrides.is_empty()
            || cmd_config.config.cue_file.is_some()
            || cfg.is_some_and(|config| config.registry.path.is_some())
            || weaver_common::diagnostic::is_future_mode_enabled()
        {
            return Err(cue_error(
                "local CUE stats requires explicit --v2 and does not accept source or resolution overrides",
            ));
        }
        if args.format.as_deref() != Some("json")
            || cmd_config.config.output.is_some()
            || cmd_config.config.templates != Path::new("stats_templates")
            || args.diagnostic.to_effective(cfg).diagnostic_stdout
        {
            return Err(cue_error(
                "local CUE stats requires explicit --format json, no output path or templates, and diagnostics on stderr",
            ));
        }
        if cfg.is_some_and(|config| {
            config.policy.skip == Some(false)
                || config.policy.paths.is_some()
                || config.policy.timeout.is_some()
                || config.policy.display_policy_coverage.is_some()
                || config.policy.finding_filters.is_some()
        }) {
            return Err(cue_error("local CUE stats does not accept policy settings"));
        }
        let (cue, mut warnings) = super::cue_directory_check::snapshot_local_for_stats(
            Path::new(path),
            &[STATS_PROJECTION],
        )?;
        if let Some(extra) = cue.validate()? {
            warnings.extend(extra);
        }
        let bytes = cue.export_raw("statsStructured", "json")?;
        io::stdout().lock().write_all(&bytes).map_err(cue_error)?;
        return Ok(ExitDirectives {
            exit_code: 0,
            warnings: Some(warnings),
        });
    }
    if let Some(files) = &cmd_config.config.cue_file {
        guard_cue_inputs(files, cmd_config.registry.v2, &args.registry, cfg)?;
        if cmd_config.config.templates != Path::new("stats_templates") {
            return Err(cue_error("CUE stats do not accept custom stats templates"));
        }
        return cue_stats(
            files,
            &cmd_config.config.format,
            cmd_config.config.output.as_deref(),
        );
    }
    #[cfg(feature = "legacy-jinja")]
    let embedded = Some(&DEFAULT_STATS_TEMPLATES);
    #[cfg(not(feature = "legacy-jinja"))]
    let embedded = None;
    let build_output = || {
        OutputProcessor::new(
            &cmd_config.config.format,
            "stats",
            embedded,
            Some(cmd_config.config.templates.clone()),
            OutputTarget::from_optional_dir(cmd_config.config.output.as_ref()),
            Params::default(),
        )
    };
    // Diagnose unavailable templates before opening the registry in the
    // restricted build. A builtin override is still a template, not a request
    // to silently fall back to the structured serializer.
    let native_legacy_text = cfg!(not(feature = "legacy-jinja"))
        && cmd_config.config.format == "text"
        && cmd_config.config.templates == Path::new("stats_templates")
        && !cmd_config.config.templates.join("text").exists();
    let preflight = if cfg!(not(feature = "legacy-jinja")) && !native_legacy_text {
        Some(build_output()?)
    } else {
        None
    };

    info!("Weaver Registry Stats");
    info!(
        "Computing stats for registry `{}`",
        cmd_config.registry.registry
    );

    let mut diag_msgs = DiagnosticMessages::empty();
    let weaver = WeaverEngine::new(
        &cmd_config.registry,
        &cmd_config.policy,
        &cmd_config.resolve,
        vdir_loader,
    );
    let resolved = weaver.load_and_resolve_main(&mut diag_msgs)?;

    if diag_msgs.has_error() {
        return Err(diag_msgs);
    }

    #[cfg(not(feature = "legacy-jinja"))]
    if native_legacy_text {
        let output = cmd_config.config.output.as_deref();
        match &resolved {
            crate::weaver::Resolved::V1(v) => render_legacy_text(
                include_str!("../../cue-native/legacy-v1-stats-text.cue"),
                &StatsContext {
                    version: "v1",
                    stats: v.resolved_schema().stats(),
                },
                output,
            ),
            crate::weaver::Resolved::V2(v) => render_legacy_text(
                include_str!("../../cue-native/legacy-v2-stats-text.cue"),
                &StatsContext {
                    version: "v2",
                    stats: v.resolved_schema().stats(),
                },
                output,
            ),
        }?;
        return Ok(ExitDirectives {
            exit_code: 0,
            warnings: None,
        });
    }

    // Preserve the default build's source-first diagnostic ordering.
    let mut output = match preflight {
        Some(output) => output,
        None => build_output()?,
    };

    match resolved {
        crate::weaver::Resolved::V1(v) => {
            let context = StatsContext {
                version: "v1",
                stats: v.resolved_schema().stats(),
            };
            output
                .generate(&context)
                .map_err(DiagnosticMessages::from)?;
        }
        crate::weaver::Resolved::V2(v) => {
            let context = StatsContext {
                version: "v2",
                stats: v.resolved_schema().stats(),
            };
            output
                .generate(&context)
                .map_err(DiagnosticMessages::from)?;
        }
    }

    Ok(ExitDirectives {
        exit_code: 0,
        warnings: None,
    })
}

#[cfg(test)]
mod tests {
    use crate::registry::stats::RegistryStatsArgs;

    #[test]
    fn test_config_cli_consistency() {
        use crate::registry::tests::assert_config_cli_consistency;
        assert_config_cli_consistency::<RegistryStatsArgs>();
    }
}
