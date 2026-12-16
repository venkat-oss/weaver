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
static DEFAULT_STATS_TEMPLATES: Dir<'_> =
    include_dir!("$CARGO_MANIFEST_DIR/defaults/stats_templates");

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

#[cfg(all(
    any(
        feature = "paired-local-v2-stats",
        all(
            feature = "paired-local-v2-stats-native-only",
            not(any(
                feature = "legacy-jinja",
                feature = "legacy-jq",
                feature = "legacy-rego"
            ))
        )
    ),
    target_os = "linux",
    target_arch = "x86_64",
    target_env = "gnu"
))]
pub(crate) fn paired_local_v2_json_stats(
    path: &Path,
    installed: &Path,
) -> Result<ExitDirectives, DiagnosticMessages> {
    use crate::registry::cue::CueExecutable;

    run_selected_paired_stats(
        path,
        || CueExecutable::bind_sibling(installed),
        |report| io::stdout().lock().write_all(report),
    )
}

#[cfg(all(
    any(
        feature = "paired-local-v2-stats",
        all(
            feature = "paired-local-v2-stats-native-only",
            not(any(
                feature = "legacy-jinja",
                feature = "legacy-jq",
                feature = "legacy-rego"
            ))
        )
    ),
    target_os = "linux",
    target_arch = "x86_64",
    target_env = "gnu"
))]
fn run_selected_paired_stats(
    path: &Path,
    bind: impl FnOnce() -> io::Result<crate::registry::cue::CueExecutable>,
    publish: impl FnOnce(&[u8]) -> io::Result<()>,
) -> Result<ExitDirectives, DiagnosticMessages> {
    use crate::registry::cue_directory_check::snapshot_local_for_stats_with;

    info!("Weaver Registry Stats");
    info!("Computing stats for registry `{}`", path.display());
    let executable =
        bind().map_err(|error| cue_error(format!("could not bind paired CUE: {error}")))?;
    let (snapshot, _warnings) =
        snapshot_local_for_stats_with(path, &[STATS_PROJECTION], &executable)?;
    let _ = snapshot.validate()?;
    let bytes = snapshot.export_raw("statsStructured", "json")?;
    publish(&bytes).map_err(cue_error)?;
    // Stock drops nonfatal resolution warnings after successful stats
    // rendering; the existing explicit CUE route still returns them.
    Ok(ExitDirectives {
        exit_code: 0,
        warnings: None,
    })
}

/// Compute stats on a semantic convention registry.
pub(crate) fn command(
    args: &RegistryStatsArgs,
    cfg: Option<&WeaverConfig>,
    vdir_loader: &VirtualDirectoryLoader,
    _allow_paired_stats: bool,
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
    // Preserve stock progress/debug output outside explicit quiet mode.
    #[cfg(all(
        feature = "paired-local-v2-stats",
        target_os = "linux",
        target_arch = "x86_64",
        target_env = "gnu"
    ))]
    if let (true, Some(VirtualDirectoryPath::LocalFolder { path })) =
        (_allow_paired_stats, &args.registry.registry)
    {
        if args.registry.v2 == Some(true)
            && args.format.as_deref() == Some("json")
            && args.templates.is_none()
            && cmd_config.config.output.is_none()
            && cmd_config.config.templates == Path::new("stats_templates")
            && !args.diagnostic.to_effective(cfg).diagnostic_stdout
            && !cmd_config.registry.follow_symlinks
            && !cmd_config.registry.include_unreferenced
            && cmd_config.resolve.schema_url_overrides.is_empty()
            && !weaver_common::diagnostic::is_future_mode_enabled()
            && !cfg.is_some_and(|config| {
                config.registry.path.is_some()
                    || config.policy.skip == Some(false)
                    || config.policy.paths.is_some()
                    || config.policy.timeout.is_some()
                    || config.policy.display_policy_coverage.is_some()
                    || config.policy.finding_filters.is_some()
            })
            && DEFAULT_STATS_TEMPLATES.get_dir("json").is_none()
        {
            if let Some(installed) = crate::paired_local_stats::installed_executable() {
                // Forge treats even a regular matching file as an override.
                // Uncertain metadata, symlinks, and any matching entry keep
                // the compatibility path. Do not invoke the renderer to probe.
                let matching = cmd_config.config.templates.join("json");
                if fs::symlink_metadata(matching)
                    .is_err_and(|error| error.kind() == io::ErrorKind::NotFound)
                {
                    return paired_local_v2_json_stats(Path::new(path), &installed);
                }
            }
        }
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

    #[cfg(all(
        feature = "paired-local-v2-stats",
        target_os = "linux",
        target_arch = "x86_64",
        target_env = "gnu"
    ))]
    #[test]
    fn selected_paired_stats_memfd_denial_is_fatal_before_stdout() {
        use super::run_selected_paired_stats;
        use std::io;
        use std::path::Path;

        // Deterministically model Linux rejecting executable memfd setup.
        // Invoke the selected route's actual runner, without changing the
        // kernel, environment, PATH, or production bind implementation.
        let eperm = io::Error::from_raw_os_error(1);
        let code = eperm.to_string();
        let result = run_selected_paired_stats(
            Path::new("source-is-not-opened-before-the-bind"),
            || Err(eperm),
            |_| panic!("a failed paired CUE bind must not emit stats stdout"),
        );
        match result {
            Ok(_) => panic!("a failed paired CUE bind must not return success"),
            Err(diagnostics) => {
                assert!(diagnostics.has_error());
                let rendered = serde_json::to_string(&diagnostics).expect("bind diagnostic");
                assert!(
                    rendered.contains("could not bind paired CUE") && rendered.contains(&code),
                    "{rendered}"
                );
            }
        }
    }

    #[test]
    fn test_config_cli_consistency() {
        use crate::registry::tests::assert_config_cli_consistency;
        assert_config_cli_consistency::<RegistryStatsArgs>();
    }
}

#[cfg(all(test, target_os = "linux", target_arch = "x86_64"))]
mod bound_runtime_tests {
    use super::STATS_PROJECTION;
    use crate::registry::cue::CueExecutable;
    use crate::registry::cue_directory_check::snapshot_local_for_stats_with;
    use sha2::{Digest, Sha256};
    use std::path::PathBuf;
    use std::process::Command;
    use std::{fs, io};

    #[test]
    #[ignore = "requires the pinned tool archive, stock Weaver, and a poisoned PATH fixture"]
    fn local_stats_uses_one_immutable_cue_for_every_stage() {
        let root = PathBuf::from(
            std::env::var_os("CARGO_MANIFEST_DIR")
                .unwrap_or_else(|| env!("CARGO_MANIFEST_DIR").into()),
        );
        let archive = std::env::var_os("WEAVER_CUE_ARCHIVE").expect("absolute pinned CUE archive");
        let stock =
            PathBuf::from(std::env::var_os("WEAVER").expect("absolute pinned stock Weaver"));
        assert!(stock.is_absolute());
        assert_eq!(
            format!(
                "{:x}",
                Sha256::digest(fs::read(&stock).expect("read stock binary"))
            ),
            "480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba"
        );
        let marker = PathBuf::from(
            std::env::var_os("WEAVER_CUE_POISON_MARKER").expect("absolute canary marker"),
        );
        let hit = Command::new("cue")
            .arg("version")
            .status()
            .expect("run dummy cue");
        assert_eq!(hit.code(), Some(72));
        assert_eq!(fs::read(&marker).expect("dummy marker"), b"hit");
        fs::remove_file(&marker).expect("reset dummy marker");

        let work = tempfile::tempdir().expect("temporary relocated pair");
        let project = root.join("cue-native");
        let original = work.path().join("before relocation");
        let pair = work.path().join("relocated pair");
        let candidate = std::env::current_exe().expect("this pilot test ELF");
        let mut hasher = Sha256::new();
        let _ = io::copy(
            &mut fs::File::open(&candidate).expect("read test ELF"),
            &mut hasher,
        )
        .expect("digest test ELF");
        let install = Command::new("python3")
            .arg(project.join("install-linux-runtime.py"))
            .args(["--target", "amd64", "--weaver"])
            .arg(candidate)
            .arg("--weaver-sha256")
            .arg(format!("{:x}", hasher.finalize()))
            .arg("--cue-archive")
            .arg(archive)
            .arg(&original)
            .output()
            .expect("run existing pair installer");
        assert!(
            install.status.success(),
            "{}",
            String::from_utf8_lossy(&install.stderr)
        );
        fs::rename(original, &pair).expect("relocate pair before binding");
        let installed = pair.join("libexec/weaver");
        let sidecar = pair.join("libexec/cue");
        let executable = CueExecutable::bind_sibling(&installed).expect("bind executable bytes");
        fs::remove_file(&sidecar).expect("unlink original sidecar");
        assert!(CueExecutable::bind_sibling(&installed).is_err());
        fs::write(&sidecar, b"not the pinned executable").expect("replace sidecar");
        match CueExecutable::bind_sibling(&installed) {
            Err(error) => assert!(
                error.to_string().contains("compiled executable pin"),
                "{error}"
            ),
            Ok(_) => panic!("a fresh binding must refuse the replaced sidecar"),
        }

        let source = work.path().join("authored");
        fs::create_dir(&source).expect("create source fixture");
        fs::write(source.join("manifest.yaml"),
            "file_format: definition_manifest/2.0\nschema_url: https://example.test/bound-stats/1.0.0\nstability: stable\n",
        ).expect("write fixture manifest");
        let _ = fs::copy(
            project.join("testdata/events/model.yaml"),
            source.join("model.yaml"),
        )
        .expect("stage unchanged event definitions");
        let config = work.path().join("weaver.toml");
        fs::write(&config, "").expect("isolate stock configuration");
        let expected = Command::new(stock)
            .args(["--quiet", "--config"])
            .arg(config)
            .args(["registry", "stats", "--v2", "--format", "json", "-r"])
            .arg(&source)
            .current_dir(work.path())
            .output()
            .expect("run pinned stock differential");
        assert!(
            expected.status.success() && expected.stderr.is_empty(),
            "{expected:?}"
        );

        let (registry, warnings) =
            snapshot_local_for_stats_with(&source, &[STATS_PROJECTION], &executable)
                .expect("raw import and snapshot bound to the same executable");
        assert!(!warnings.is_empty() && !warnings.has_error());
        assert!(registry.validate().expect("bound CUE validation").is_none());
        let actual = registry
            .export_raw("statsStructured", "json")
            .expect("bound stats projection");
        assert_eq!(
            executable
                .launch_trace()
                .iter()
                .map(String::as_str)
                .collect::<Vec<_>>(),
            ["import", "import", "export", "export", "vet", "export"]
        );
        assert!(!marker.exists(), "ambient CUE was used by bound stats");
        let decode = |bytes: &[u8]| {
            let mut document: serde_json::Value =
                serde_json::from_slice(bytes).expect("JSON stats");
            // Stock's event names use a hash-map order, with no report meaning.
            document["registry"]["events"]["event_names"]
                .as_array_mut()
                .expect("event names")
                .sort_by(|left, right| left.as_str().cmp(&right.as_str()));
            document
        };
        assert_eq!(decode(&actual), decode(&expected.stdout));
    }
}
