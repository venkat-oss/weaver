// SPDX-License-Identifier: Apache-2.0

//! Update markdown files that contain markers indicating the templates used to
//! update the specified sections.

use crate::registry::cue::{cue_error, guard_cue_inputs};
use crate::registry::generate::{
    cue_markdown_projections, cue_otel_entity_projections, cue_otel_event_projections,
    cue_otel_span_projections, generate_params_shared, resolve_templates_root, MarkdownSource,
    CUE_OTEL_ENTITY_MARKDOWN, CUE_OTEL_EVENT_MARKDOWN, CUE_OTEL_SIGNALS_MARKDOWN,
    CUE_OTEL_SPAN_MARKDOWN,
};
use crate::registry::{load_config, RegistryArgs};
use crate::weaver::WeaverEngine;
use crate::{DiagnosticArgs, ExitDirectives};
use clap::Args;
use miette::Diagnostic;
use serde_json::Value;
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    io::Write,
    path::{Path, PathBuf},
};
use weaver_common::diagnostic::{is_future_mode_enabled, DiagnosticMessage, DiagnosticMessages};
use weaver_common::vdir::{VirtualDirectoryLoader, VirtualDirectoryPath};
use weaver_common::{log_error, log_info, log_success, Error};
use weaver_config::{WeaverCommand, WeaverConfig as ProjectWeaverConfig};
use weaver_forge::config::WeaverConfig;
use weaver_forge::file_loader::FileSystemFileLoader;
use weaver_forge::{OutputProcessor, OutputTarget};
use weaver_macros::weaver_command;
use weaver_semconv_gen::{
    replace_static_otel_entity_snippets, replace_static_otel_event_snippets,
    replace_static_otel_signal_snippets, replace_static_otel_span_snippets,
    replace_static_snippets, MarkdownSnippetGenerator, SnipperGeneratorV2, SnippetGenerator,
};

#[derive(thiserror::Error, Debug, serde::Serialize, Diagnostic)]
enum UpdateMarkdownError {
    /// The update-markdown command found differences in dry-run.
    #[error("The update-markdown command found differences in dry-run.")]
    MarkdownNotUpToDate,

    /// The update-markdown command ran into a fatal error.
    #[error("weaver registry update-markdown failed.")]
    MarkdownUpdateFailed,
}

/// Update generated sections inside Markdown files from a resolved registry.
#[weaver_command(section = "update-markdown", no_policy)]
#[derive(Debug, Args, WeaverCommand)]
pub struct RegistryUpdateMarkdownArgs {
    /// Path to the directory where the markdown files are located.
    #[config_only]
    pub markdown_dir: Option<String>,

    /// Parameters to specify the semantic convention registry
    #[command(flatten)]
    #[shared(registry)]
    registry: RegistryArgs,

    /// Standalone registry source for CUE Markdown targets. Can be repeated.
    #[arg(long, conflicts_with = "registry")]
    #[config]
    pub cue_file: Option<Vec<PathBuf>>,

    /// Whether or not to run updates in dry-run mode.
    /// A bare `--dry-run` means `true`; when passing an explicit value, the
    /// `=` form is required (e.g. `--dry-run=false`).
    #[arg(long, num_args = 0..=1, default_missing_value = "true", require_equals = true)]
    #[config(default = "false")]
    pub dry_run: Option<bool>,

    /// Optional path to the attribute registry.
    /// If provided, all attributes will be linked here.
    #[arg(long)]
    #[config]
    pub attribute_registry_base_url: Option<String>,

    /// Parameters key=value, defined in the command line, to pass to the templates.
    /// The value must be a valid YAML value.
    #[arg(short = 'D', long, value_parser = crate::registry::generate::parse_key_val)]
    pub param: Option<Vec<(String, Value)>>,

    /// Parameters, defined in a YAML file, to pass to the templates.
    #[arg(long)]
    pub params: Option<PathBuf>,

    /// Path to the directory where the templates are located.
    /// Note: `registry update-markdown` will look for a specific jinja template:
    ///   {templates}/{target}/snippet.md.j2, or {templates}/registry/{target}/snippet.md.j2
    ///   if a `registry` subdirectory is present.
    #[arg(short = 't', long)]
    #[config(default = "templates")]
    pub templates: Option<String>,

    /// The target to generate snippets with.
    /// Note: `registry update-markdown` will look for a specific jinja template:
    ///   {templates}/{target}/snippet.md.j2, or {templates}/registry/{target}/snippet.md.j2
    ///   if a `registry` subdirectory is present.
    #[arg(long)]
    #[config]
    pub target: Option<String>,

    /// Parameters to specify the diagnostic format.
    #[command(flatten)]
    #[shared(diagnostic)]
    pub diagnostic: DiagnosticArgs,
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
struct SignalSnippetPlan {
    snippets: BTreeMap<String, String>,
    deprecated_events: BTreeSet<String>,
}

fn update_cue_markdown(
    source: MarkdownSource<'_>,
    root: &Path,
    dry_run: bool,
    target: &str,
) -> Result<ExitDirectives, DiagnosticMessages> {
    let otel_span = target == CUE_OTEL_SPAN_MARKDOWN;
    let projections = if otel_span {
        let mut projections = cue_otel_span_projections();
        projections.push((
            "otel_span_snippets.cue",
            include_str!("../../cue-native/otel-span-snippets.cue"),
        ));
        projections
    } else if target == CUE_OTEL_SIGNALS_MARKDOWN {
        let mut projections = cue_otel_entity_projections();
        projections.extend([
            (
                "otel_span_snippets.cue",
                include_str!("../../cue-native/otel-span-snippets.cue"),
            ),
            (
                "otel_event_markdown.cue",
                include_str!("../../cue-native/otel-event-markdown.cue"),
            ),
            (
                "otel_entity_snippets.cue",
                include_str!("../../cue-native/otel-entity-snippets.cue"),
            ),
            (
                "otel_metric_markdown.cue",
                include_str!("../../cue-native/otel-metric-markdown.cue"),
            ),
            (
                "otel_signal_snippets.cue",
                include_str!("../../cue-native/otel-signal-snippets.cue"),
            ),
        ]);
        projections
    } else if target == CUE_OTEL_EVENT_MARKDOWN {
        cue_otel_event_projections()
    } else if target == CUE_OTEL_ENTITY_MARKDOWN {
        let mut projections = cue_otel_entity_projections();
        projections.push((
            "otel_entity_snippets.cue",
            include_str!("../../cue-native/otel-entity-snippets.cue"),
        ));
        projections
    } else {
        cue_markdown_projections(target != "cue-metric-markdown")
    };
    let mixed = target == CUE_OTEL_SIGNALS_MARKDOWN;
    let (cue, warnings) = source.snapshot(&projections, mixed)?;
    let (snippets, deprecated_events) = if mixed {
        let plan: SignalSnippetPlan = cue.export("otelSignalSnippetPlan")?;
        (plan.snippets, plan.deprecated_events)
    } else {
        let expression = match target {
            CUE_OTEL_SPAN_MARKDOWN => "otelSpanSnippets",
            CUE_OTEL_EVENT_MARKDOWN => "otelEventSnippets",
            CUE_OTEL_ENTITY_MARKDOWN => "otelEntitySnippets",
            "cue-registry-markdown" => "registrySnippets",
            _ => "metricSnippets",
        };
        let deprecated_events = if target == CUE_OTEL_EVENT_MARKDOWN {
            cue.export("[for id, event in resolvedRegistry.events for field, _ in event if field == \"deprecated\" {id}]")?
        } else {
            BTreeSet::new()
        };
        (cue.export(expression)?, deprecated_events)
    };

    let mut edits = Vec::new();
    let mut stale = false;
    for entry in walkdir::WalkDir::new(root)
        .sort_by_file_name()
        .follow_root_links(false)
    {
        let entry = entry.map_err(cue_error)?;
        let path = entry.path();
        let with_path =
            |error: &dyn std::fmt::Display| cue_error(format!("{}: {error}", path.display()));
        if path.extension().is_none_or(|ext| ext != "md") {
            continue;
        }
        if entry.file_type().is_symlink() {
            return Err(cue_error(format!(
                "refusing Markdown symlink {}",
                path.display()
            )));
        }
        if !entry.file_type().is_file() {
            continue;
        }
        let original = fs::read_to_string(path).map_err(|e| with_path(&e))?;
        let updated = if otel_span {
            replace_static_otel_span_snippets(&original, &snippets)
        } else if target == CUE_OTEL_SIGNALS_MARKDOWN {
            replace_static_otel_signal_snippets(&original, &snippets, &deprecated_events)
        } else if target == CUE_OTEL_EVENT_MARKDOWN {
            replace_static_otel_event_snippets(&original, &snippets, &deprecated_events)
        } else if target == CUE_OTEL_ENTITY_MARKDOWN {
            replace_static_otel_entity_snippets(&original, &snippets)
        } else {
            replace_static_snippets(&original, &snippets)
        }
        .map_err(|e| with_path(&e))?;
        if updated != original {
            if dry_run {
                stale = true;
                continue;
            }
            let permissions = fs::metadata(path).map_err(|e| with_path(&e))?.permissions();
            edits.push((path.to_path_buf(), original, updated, permissions));
        }
    }

    if stale {
        let mut diagnostics = DiagnosticMessages::from(UpdateMarkdownError::MarkdownNotUpToDate);
        if let Some(warnings) = warnings {
            diagnostics.extend(warnings);
        }
        return Err(diagnostics);
    }

    // Prepare replacements before touching originals. Each file is replaced atomically.
    let mut staged = Vec::with_capacity(edits.len());
    for (path, original, updated, permissions) in edits {
        let parent = path
            .parent()
            .ok_or_else(|| cue_error("Markdown file has no parent directory"))?;
        let mut temp = tempfile::NamedTempFile::new_in(parent).map_err(cue_error)?;
        temp.write_all(updated.as_bytes()).map_err(cue_error)?;
        temp.as_file()
            .set_permissions(permissions)
            .map_err(cue_error)?;
        staged.push((path, original, temp));
    }
    for (path, original, _) in &staged {
        if !fs::symlink_metadata(path).map_err(cue_error)?.is_file()
            || fs::read_to_string(path).map_err(cue_error)? != *original
        {
            return Err(cue_error(format!(
                "Markdown file changed during update: {}",
                path.display()
            )));
        }
    }
    for (path, _, temp) in staged {
        let _ = temp.persist(path).map_err(cue_error)?;
    }

    Ok(ExitDirectives {
        exit_code: 0,
        warnings,
    })
}

/// Update markdown files.
pub(crate) fn command(
    args: &RegistryUpdateMarkdownArgs,
    cfg: Option<&ProjectWeaverConfig>,
    vdir_loader: &VirtualDirectoryLoader,
) -> Result<ExitDirectives, DiagnosticMessages> {
    fn is_markdown(entry: &walkdir::DirEntry) -> bool {
        let path = entry.path();
        let extension = path.extension().unwrap_or_else(|| std::ffi::OsStr::new(""));
        path.is_file() && extension == "md"
    }

    let cmd_config = load_config(args, cfg)?;
    let config = cmd_config.config;

    let markdown_dir = config.markdown_dir.ok_or_else(|| {
        DiagnosticMessages::from(super::Error::Config {
            error: "markdown_dir is required (set via CLI argument or [update-markdown] config)"
                .to_owned(),
        })
    })?;
    let explicit_entity_directory = args.target.as_deref() == Some(CUE_OTEL_ENTITY_MARKDOWN)
        && args.registry.registry.is_some();
    if config.cue_file.is_some()
        || config.target.as_deref() == Some(CUE_OTEL_SIGNALS_MARKDOWN)
        || explicit_entity_directory
    {
        let Some(
            target @ ("cue-metric-markdown"
            | "cue-registry-markdown"
            | CUE_OTEL_SPAN_MARKDOWN
            | CUE_OTEL_EVENT_MARKDOWN
            | CUE_OTEL_ENTITY_MARKDOWN
            | CUE_OTEL_SIGNALS_MARKDOWN),
        ) = config.target.as_deref()
        else {
            return Err(cue_error(
                "--cue-file requires --target cue-metric-markdown, cue-registry-markdown, cue-otel-span-markdown, cue-otel-event-markdown, cue-otel-entity-markdown, or cue-otel-signals-markdown",
            ));
        };
        if config.templates != "templates"
            || args.templates.is_some()
            || args.param.is_some()
            || args.params.is_some()
            || config.attribute_registry_base_url.is_some()
            || cfg.is_some_and(|c| c.template != Default::default())
        {
            return Err(cue_error(
                "CUE snippets do not support legacy templates, template params, or attribute links",
            ));
        }
        let path = Path::new(&markdown_dir);
        if !fs::symlink_metadata(path).map_err(cue_error)?.is_dir() {
            return Err(cue_error("markdown_dir must be a directory, not a symlink"));
        }
        let source = if let Some(files) = &config.cue_file {
            guard_cue_inputs(files, cmd_config.registry.v2, &args.registry, cfg)?;
            MarkdownSource::CueFiles(files, None)
        } else {
            if cfg.is_some_and(|c| c.policy != Default::default()) {
                return Err(cue_error(
                    "local CUE Markdown snippets do not accept policy settings",
                ));
            }
            MarkdownSource::local_v2(
                &args.registry,
                &cmd_config.registry,
                &cmd_config.resolve,
                cfg,
            )?
        };
        return update_cue_markdown(source, path, config.dry_run, target);
    }
    if let Some(
        target @ ("cue-metric-markdown"
        | "cue-registry-markdown"
        | CUE_OTEL_SPAN_MARKDOWN
        | CUE_OTEL_EVENT_MARKDOWN
        | CUE_OTEL_ENTITY_MARKDOWN),
    ) = config.target.as_deref()
    {
        return Err(cue_error(format!("{target} requires --cue-file")));
    }
    // Legacy directives may contain arbitrary queries. Reject the entire
    // operation before traversing or editing a subset of Markdown files.
    weaver_forge::require_jq()?;
    let dry_run = config.dry_run;
    let attribute_registry_base_url = config.attribute_registry_base_url;
    let templates_path = config
        .templates
        .parse::<VirtualDirectoryPath>()
        .map_err(|e| {
            DiagnosticMessages::from(super::Error::Config {
                error: format!("invalid templates path: {e}"),
            })
        })?;
    let target = config.target.ok_or_else(|| {
        DiagnosticMessages::from(super::Error::Config {
            error: "target is required (set via --target or [update-markdown] config)".to_owned(),
        })
    })?;

    let mut diag_msgs = DiagnosticMessages::empty();
    let params = generate_params_shared(&args.param, &args.params)?;

    // Construct a generator with the resolved target and templates.
    let templates_dir =
        vdir_loader
            .open(&templates_path)
            .map_err(|e| Error::InvalidVirtualDirectory {
                path: templates_path.to_string(),
                error: e.to_string(),
            })?;
    let output = {
        let loader =
            FileSystemFileLoader::try_new(resolve_templates_root(&templates_dir), &target)?;
        let mut config = WeaverConfig::try_from_loader(&loader)?;
        crate::registry::apply_template_config(&mut config, cfg);
        OutputProcessor::from_template_config(config, loader, params, OutputTarget::Stdout)?
    };
    let weaver = WeaverEngine::new(
        &cmd_config.registry,
        &cmd_config.policy,
        &cmd_config.resolve,
        vdir_loader,
    );
    let resolved = weaver.load_and_resolve_main(&mut diag_msgs)?;
    let generator: Box<dyn MarkdownSnippetGenerator> = match resolved {
        crate::weaver::Resolved::V2(resolved_v2) => {
            // TODO - extract both resolved and template in one go.
            let template_schema = resolved_v2.template_schema().clone();
            Box::new(SnipperGeneratorV2::new(
                resolved_v2.into_resolved_schema(),
                template_schema,
                output,
            )?)
        }
        crate::weaver::Resolved::V1(resolved_v1) => Box::new(SnippetGenerator::new(
            resolved_v1.into_resolved_schema(),
            output,
        )),
    };

    if is_future_mode_enabled() && !diag_msgs.is_empty() {
        // If we are in future mode and there are diagnostics, return them
        // without generating any snippets.
        return Err(diag_msgs);
    }

    log_success("Registry resolved successfully");
    let operation = if dry_run { "Validating" } else { "Updating" };
    let mut has_error = false;
    for entry in walkdir::WalkDir::new(&markdown_dir)
        .into_iter()
        .filter_map(|e| match e {
            Ok(v) if is_markdown(&v) => Some(v),
            _ => None,
        })
    {
        log_info(format!("{}: ${}", operation, entry.path().display()));
        if let Err(error) = generator.update_markdown(
            &entry.path().display().to_string(),
            dry_run,
            attribute_registry_base_url.as_deref(),
        ) {
            has_error = true;
            log_error(error);
        }
    }
    if has_error {
        let error = if dry_run {
            UpdateMarkdownError::MarkdownNotUpToDate
        } else {
            UpdateMarkdownError::MarkdownUpdateFailed
        };
        return Err(error.into());
    }

    if !diag_msgs.is_empty() {
        return Err(diag_msgs);
    }

    Ok(ExitDirectives {
        exit_code: 0,
        warnings: None,
    })
}

/// Converts from our local error to a diagnostic message response.
impl From<UpdateMarkdownError> for DiagnosticMessages {
    fn from(error: UpdateMarkdownError) -> Self {
        DiagnosticMessages::new(vec![DiagnosticMessage::new(error)])
    }
}

#[cfg(test)]
mod tests {
    use crate::cli::{Cli, Commands};
    use crate::registry::update_markdown::RegistryUpdateMarkdownArgs;
    use crate::registry::RegistrySubCommand;
    #[cfg(all(feature = "legacy-jinja", feature = "legacy-jq"))]
    use crate::registry::{RegistryArgs, RegistryCommand};
    #[cfg(all(feature = "legacy-jinja", feature = "legacy-jq"))]
    use crate::run_command;
    use clap::Parser;
    #[cfg(all(feature = "legacy-jinja", feature = "legacy-jq"))]
    use std::io::Write;
    #[cfg(all(feature = "legacy-jinja", feature = "legacy-jq"))]
    use weaver_common::vdir::VirtualDirectoryPath;
    #[cfg(all(feature = "legacy-jinja", feature = "legacy-jq"))]
    use zip::write::FileOptions;

    #[test]
    fn test_config_cli_consistency() {
        use crate::registry::tests::assert_config_cli_consistency;
        assert_config_cli_consistency::<RegistryUpdateMarkdownArgs>();
    }

    #[cfg(all(feature = "legacy-jinja", feature = "legacy-jq"))]
    #[test]
    fn test_registry_update_markdown() {
        let cli = Cli {
            debug: 0,
            quiet: false,
            future: false,
            allow_git_credentials: false,
            config: None,
            vdir_max_size: None,
            vdir_max_archive_files: None,
            command: Some(Commands::Registry(RegistryCommand {
                command: RegistrySubCommand::UpdateMarkdown(RegistryUpdateMarkdownArgs {
                    cue_file: None,
                    markdown_dir: Some("data/update_markdown/markdown".to_owned()),
                    registry: RegistryArgs {
                        registry: Some(VirtualDirectoryPath::LocalFolder {
                            path: "data/update_markdown/registry".to_owned(),
                        }),
                        ..Default::default()
                    },
                    dry_run: Some(true),
                    attribute_registry_base_url: Some("/docs/attributes-registry".to_owned()),
                    templates: Some("data/update_markdown/templates".to_owned()),
                    diagnostic: Default::default(),
                    target: Some("markdown".to_owned()),
                    param: None,
                    params: None,
                }),
            })),
        };

        let exit_directive = run_command(&cli);
        // The command should succeed.
        assert_eq!(exit_directive.exit_code, 0);
    }

    #[cfg(all(feature = "legacy-jinja", feature = "legacy-jq"))]
    #[test]
    fn test_registry_update_markdown_templates_without_registry_subdir() {
        // Build a templates directory that has NO `registry` subdirectory and holds
        // the target template directly at `{templates}/{target}/snippet.md.j2`.
        let temp_dir = tempfile::TempDir::new().expect("failed to create temp dir");
        let target_dir = temp_dir.path().join("markdown");
        std::fs::create_dir_all(&target_dir).expect("failed to create target dir");
        let _ = std::fs::copy(
            "data/update_markdown/templates/registry/markdown/snippet.md.j2",
            target_dir.join("snippet.md.j2"),
        )
        .expect("failed to copy snippet template");

        let cli = Cli {
            debug: 0,
            quiet: false,
            future: false,
            allow_git_credentials: false,
            config: None,
            vdir_max_size: None,
            vdir_max_archive_files: None,
            command: Some(Commands::Registry(RegistryCommand {
                command: RegistrySubCommand::UpdateMarkdown(RegistryUpdateMarkdownArgs {
                    cue_file: None,
                    markdown_dir: Some("data/update_markdown/markdown".to_owned()),
                    registry: RegistryArgs {
                        registry: Some(VirtualDirectoryPath::LocalFolder {
                            path: "data/update_markdown/registry".to_owned(),
                        }),
                        ..Default::default()
                    },
                    dry_run: Some(true),
                    attribute_registry_base_url: Some("/docs/attributes-registry".to_owned()),
                    templates: Some(
                        temp_dir
                            .path()
                            .to_str()
                            .expect("temp dir path is valid UTF-8")
                            .to_owned(),
                    ),
                    diagnostic: Default::default(),
                    target: Some("markdown".to_owned()),
                    param: None,
                    params: None,
                }),
            })),
        };

        let exit_directive = run_command(&cli);
        // The command should succeed.
        assert_eq!(exit_directive.exit_code, 0);
    }

    #[cfg(all(feature = "legacy-jinja", feature = "legacy-jq"))]
    #[test]
    fn test_registry_update_markdown_dryrun() {
        let markdown_dir = "tests/markdown_update_dryrun/current_output";
        let template_dir = "tests/markdown_update_dryrun/templates";
        let schema_dir = "tests/markdown_update_dryrun/model";

        let cli = Cli {
            debug: 0,
            quiet: false,
            future: false,
            allow_git_credentials: false,
            config: None,
            vdir_max_size: None,
            vdir_max_archive_files: None,
            command: Some(Commands::Registry(RegistryCommand {
                command: RegistrySubCommand::UpdateMarkdown(RegistryUpdateMarkdownArgs {
                    cue_file: None,
                    markdown_dir: Some(markdown_dir.to_owned()),
                    registry: RegistryArgs {
                        registry: Some(VirtualDirectoryPath::LocalFolder {
                            path: schema_dir.to_owned(),
                        }),
                        ..Default::default()
                    },
                    dry_run: Some(true),
                    attribute_registry_base_url: None,
                    templates: Some(template_dir.to_owned()),
                    diagnostic: Default::default(),
                    target: Some("markdown".to_owned()),
                    param: None,
                    params: None,
                }),
            })),
        };
        let exit_directive = run_command(&cli);
        // The command should not fail
        assert_ne!(exit_directive.exit_code, 0);
    }

    // Helper that will construct a zip file from a directory.
    // This means we can test zip-file extraction and lifetimes but don't need to check in
    // a binary zip file into git, which is hard to inspect the contents of.
    #[cfg(all(feature = "legacy-jinja", feature = "legacy-jq"))]
    fn create_zip_from_dir(src_dir: &str, zip_path: &std::path::Path) {
        let file = std::fs::File::create(zip_path).expect("failed to create zip file");
        let mut zip = zip::ZipWriter::new(file);

        for entry in walkdir::WalkDir::new(src_dir) {
            let entry = entry.expect("failed to read directory entry");
            let path = entry.path();
            if path.is_file() {
                let relative_path = path.strip_prefix(src_dir).expect("failed to strip prefix");
                let zip_path_in_archive = format!("templates/{}", relative_path.to_str().unwrap());
                zip.start_file(zip_path_in_archive, FileOptions::<()>::default())
                    .expect("failed to add file to zip");
                let content = std::fs::read(path).expect("failed to read file");
                zip.write_all(&content)
                    .expect("failed to write to zip file");
            }
        }
        let _ = zip.finish().expect("failed to finish zip file");
    }

    #[cfg(all(feature = "legacy-jinja", feature = "legacy-jq"))]
    #[test]
    fn test_registry_update_markdown_zip_templates() {
        let schema_dir = "tests/markdown_update_dryrun/model";

        let temp_dir = tempfile::TempDir::new().expect("failed to create temp dir");
        let markdown_dir = temp_dir.path().to_path_buf();
        let zip_path = temp_dir.path().join("templates.zip");

        // Create a zip file for templates from test_data/test_template_package
        create_zip_from_dir("test_data/test_template_package", &zip_path);

        // Copy test.md to temp_dir so WalkDir finds it.
        let _ = std::fs::copy(
            "tests/markdown_update_dryrun/current_output/test.md",
            markdown_dir.join("test.md"),
        )
        .expect("failed to copy test file");

        let cli = Cli {
            debug: 0,
            quiet: false,
            future: false,
            allow_git_credentials: false,
            config: None,
            vdir_max_size: None,
            vdir_max_archive_files: None,
            command: Some(Commands::Registry(RegistryCommand {
                command: RegistrySubCommand::UpdateMarkdown(RegistryUpdateMarkdownArgs {
                    cue_file: None,
                    markdown_dir: Some(markdown_dir.to_str().unwrap().to_owned()),
                    registry: RegistryArgs {
                        registry: Some(VirtualDirectoryPath::LocalFolder {
                            path: schema_dir.to_owned(),
                        }),
                        ..Default::default()
                    },
                    dry_run: Some(false), // Generate files first
                    attribute_registry_base_url: None,
                    templates: Some(zip_path.to_str().unwrap().to_owned()),
                    diagnostic: Default::default(),
                    target: Some("markdown".to_owned()),
                    param: None,
                    params: None,
                }),
            })),
        };
        let exit_directive = run_command(&cli);
        assert_eq!(exit_directive.exit_code, 0, "First run (generation) failed");

        // Second run: verify no differences
        let cli_verify = Cli {
            debug: 0,
            quiet: false,
            future: false,
            allow_git_credentials: false,
            config: None,
            vdir_max_size: None,
            vdir_max_archive_files: None,
            command: Some(Commands::Registry(RegistryCommand {
                command: RegistrySubCommand::UpdateMarkdown(RegistryUpdateMarkdownArgs {
                    cue_file: None,
                    markdown_dir: Some(markdown_dir.to_str().unwrap().to_owned()),
                    registry: RegistryArgs {
                        registry: Some(VirtualDirectoryPath::LocalFolder {
                            path: schema_dir.to_owned(),
                        }),
                        ..Default::default()
                    },
                    dry_run: Some(true), // Verify
                    attribute_registry_base_url: None,
                    templates: Some(zip_path.to_str().unwrap().to_owned()),
                    diagnostic: Default::default(),
                    target: Some("markdown".to_owned()),
                    param: None,
                    params: None,
                }),
            })),
        };
        let exit_directive_verify = run_command(&cli_verify);
        assert_eq!(
            exit_directive_verify.exit_code, 0,
            "Second run (verification) failed"
        );
    }

    #[test]
    fn test_registry_update_markdown_parse_bare_dry_run() {
        let cli = Cli::try_parse_from([
            "weaver",
            "registry",
            "update-markdown",
            "--registry=./data/update_markdown/registry",
            "--templates=./data/update_markdown/templates",
            "--target=markdown",
            "--dry-run",
            "./data/update_markdown/markdown",
        ])
        .expect("expected bare --dry-run to parse");

        let Commands::Registry(registry_cmd) = cli.command.expect("command should be set") else {
            panic!("expected registry command");
        };
        let RegistrySubCommand::UpdateMarkdown(args) = registry_cmd.command else {
            panic!("expected update-markdown command");
        };

        assert_eq!(args.dry_run, Some(true));
        assert_eq!(
            args.markdown_dir.as_deref(),
            Some("./data/update_markdown/markdown")
        );
    }

    #[test]
    fn test_registry_update_markdown_parse_dry_run_equals_false() {
        let cli = Cli::try_parse_from([
            "weaver",
            "registry",
            "update-markdown",
            "--registry=./data/update_markdown/registry",
            "--templates=./data/update_markdown/templates",
            "--target=markdown",
            "--dry-run=false",
            "./data/update_markdown/markdown",
        ])
        .expect("expected --dry-run=false to parse");

        let Commands::Registry(registry_cmd) = cli.command.expect("command should be set") else {
            panic!("expected registry command");
        };
        let RegistrySubCommand::UpdateMarkdown(args) = registry_cmd.command else {
            panic!("expected update-markdown command");
        };

        assert_eq!(args.dry_run, Some(false));
        assert_eq!(
            args.markdown_dir.as_deref(),
            Some("./data/update_markdown/markdown")
        );
    }
}
