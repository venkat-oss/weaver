// SPDX-License-Identifier: Apache-2.0

//! Generate a diff between two versions of a semantic convention registry.

use crate::registry::cue::{cue_error, guard_cue_inputs, CueRegistry};
use crate::registry::{load_config, Error, RegistryArgs};
use crate::weaver::WeaverEngine;
use crate::{DiagnosticArgs, ExitDirectives};
use clap::Args;
#[cfg(feature = "legacy-jinja")]
use include_dir::{include_dir, Dir};
use log::info;
use std::fs;
use std::io::{self, ErrorKind, Write};
use std::path::{Path, PathBuf};
use std::process::Command;
use weaver_common::diagnostic::DiagnosticMessages;
use weaver_common::vdir::{VirtualDirectoryLoader, VirtualDirectoryPath};
use weaver_config::{WeaverCommand, WeaverConfig};
use weaver_forge::config::Params;
use weaver_forge::{OutputProcessor, OutputTarget};
use weaver_macros::weaver_command;
use weaver_semconv::registry_repo::RegistryRepo;

mod role_evolution;

/// Embedded default schema changes templates
#[cfg(feature = "legacy-jinja")]
static DEFAULT_DIFF_TEMPLATES: Dir<'_> =
    include_dir!("$CARGO_MANIFEST_DIR/defaults/diff_templates");

/// Compare two versions of a semantic convention registry and report the differences.
#[weaver_command(section = "diff", no_policy)]
#[derive(Debug, Args, WeaverCommand)]
pub struct RegistryDiffArgs {
    /// Parameters to specify the semantic convention registry
    #[command(flatten)]
    #[shared(registry)]
    registry: RegistryArgs,

    /// Parameters to specify the baseline semantic convention registry
    #[arg(long)]
    baseline_registry: Option<VirtualDirectoryPath>,

    /// Head CUE source for a native v2 diff (repeat for multiple files).
    #[arg(long, conflicts_with_all = ["registry", "baseline_registry"])]
    #[config]
    cue_file: Option<Vec<PathBuf>>,

    /// Baseline CUE source for a native v2 diff (repeat for multiple files).
    #[arg(long, conflicts_with = "baseline_registry")]
    #[config]
    cue_baseline_file: Option<Vec<PathBuf>>,

    /// JSON evolution mapping for the two CUE snapshots. Requires --format json.
    #[arg(long, conflicts_with_all = ["registry", "baseline_registry"])]
    #[config]
    cue_evolution_map: Option<PathBuf>,

    /// Use the exact source-pinned SemConv role evolution mapping (Linux, JSON stdout only).
    #[arg(long)]
    cue_pinned_role_evolution: bool,

    /// Intermediate CUE snapshot for a composed two-edge evolution batch.
    #[arg(long, conflicts_with_all = ["registry", "baseline_registry"])]
    #[config]
    cue_evolution_middle_file: Option<PathBuf>,

    /// Second JSON mapping, from the intermediate snapshot to the head.
    #[arg(long, conflicts_with_all = ["registry", "baseline_registry"])]
    #[config]
    cue_evolution_next_map: Option<PathBuf>,

    /// Explicit direction for a composed batch. Required for rollout-only and two-rename paths.
    #[arg(long, value_parser = ["forward", "reverse"])]
    #[config]
    cue_evolution_direction: Option<String>,

    /// JSON record with direction and value; spans also require kind "span_attribute_rename".
    /// When omitted, show the evolution plan.
    #[arg(long, conflicts_with_all = ["registry", "baseline_registry"])]
    #[config]
    cue_evolution_record: Option<PathBuf>,

    /// JSON inventory and scans to assess a declared rollback cohort locally.
    #[arg(long, conflicts_with_all = ["registry", "baseline_registry", "cue_evolution_record"])]
    #[config]
    cue_evolution_cohort: Option<PathBuf>,

    /// JSON batch of identified metric records; see the mapping for allowed directions.
    #[arg(long, conflicts_with_all = [
        "registry", "baseline_registry", "cue_evolution_record", "cue_evolution_cohort"
    ])]
    #[config]
    cue_evolution_batch: Option<PathBuf>,

    /// Opt into scoped stock Markdown rendered by CUE for a local V2 diff (stdout only).
    #[arg(long)]
    cue_stock_markdown: bool,

    /// Format used to render the schema changes. Predefined formats are: ansi, json,
    /// and markdown.
    #[arg(long, alias = "diff-format")]
    #[config(default = "ansi")]
    format: Option<String>,

    /// Path to the directory where the schema changes templates are located.
    #[arg(long, alias = "diff-template")]
    #[config(default = "diff_templates")]
    templates: Option<PathBuf>,

    /// Path to the directory where the generated artifacts will be saved.
    /// If not specified, the diff report is printed to stdout
    #[arg(short, long)]
    #[config]
    output: Option<PathBuf>,

    /// Parameters to specify the diagnostic format.
    #[command(flatten)]
    #[shared(diagnostic)]
    pub(crate) diagnostic: DiagnosticArgs,
}

#[derive(Clone, Copy)]
enum CueDiffFormat {
    Json,
    Markdown,
    Ansi,
    AnsiStats,
}

impl CueDiffFormat {
    fn parse(value: &str) -> Option<Self> {
        match value {
            "json" => Some(Self::Json),
            "markdown" => Some(Self::Markdown),
            "ansi" => Some(Self::Ansi),
            "ansi-stats" => Some(Self::AnsiStats),
            _ => None,
        }
    }

    fn filename(self) -> &'static str {
        match self {
            Self::Json => "diff.json",
            Self::Markdown => "diff.md",
            Self::Ansi | Self::AnsiStats => "diff.txt",
        }
    }

    fn text_projection(self) -> Option<(&'static str, &'static str, &'static str)> {
        const ANSI: &str = include_str!("../../cue-native/diff-ansi.cue");
        match self {
            Self::Json => None,
            Self::Markdown => Some((
                "diff_markdown.cue",
                include_str!("../../cue-native/diff-markdown.cue"),
                "diffMarkdown",
            )),
            Self::Ansi => Some(("diff_ansi.cue", ANSI, "diffANSI")),
            Self::AnsiStats => Some(("diff_ansi.cue", ANSI, "diffANSIStats")),
        }
    }
}

#[derive(Default, serde::Deserialize)]
struct DiffTemplateOverride {
    templates: Option<PathBuf>,
}

fn is_ordinary_markdown_target(args: &RegistryDiffArgs, cfg: Option<&WeaverConfig>) -> bool {
    args.templates.is_none()
        && !cfg.is_some_and(|config| {
            config.template != Default::default()
                || config
                    .command_config::<DiffTemplateOverride>("diff")
                    .map_or(true, |overrides| overrides.templates.is_some())
        })
}

fn render_legacy_v2_builtin_text(
    changes: &crate::weaver::DiffV2Context<'_>,
    format: CueDiffFormat,
    output: Option<&Path>,
    scoped_markdown: bool,
) -> Result<(), DiagnosticMessages> {
    let terminal = match format {
        CueDiffFormat::Ansi => "ANSI",
        CueDiffFormat::AnsiStats => "ANSI stats",
        CueDiffFormat::Markdown => "Markdown",
        CueDiffFormat::Json => return Err(cue_error("expected a builtin text diff format")),
    };
    let (name, source, expression) = format
        .text_projection()
        .expect("builtin text formats have a text projection");
    let expression = if scoped_markdown {
        "diffMarkdownScopedStock"
    } else if matches!(format, CueDiffFormat::Markdown) {
        "diffMarkdownStock"
    } else {
        expression
    };
    let stage = tempfile::tempdir().map_err(cue_error)?;
    let model = stage.path().join("legacy_diff.cue");
    let renderer = stage.path().join(name);
    let encoded = serde_json::to_string(changes).map_err(cue_error)?;
    fs::write(renderer.as_path(), source).map_err(cue_error)?;
    fs::write(&model, format!("package registry\ndiffJSON: {encoded}\n")).map_err(cue_error)?;
    let mut command = Command::new("cue");
    let _ = command
        .current_dir(stage.path())
        .env("CUE_REGISTRY", "none")
        .env("CUE_CACHE_DIR", stage.path().join("cue-cache"))
        .args(["export", "-e", expression, "--out", "text"])
        .arg(renderer)
        .arg(model);
    if scoped_markdown {
        let scope = stage.path().join("scoped_stock_markdown.cue");
        fs::write(
            &scope,
            include_str!("../../cue-native/diff-stock-markdown-scope.cue"),
        )
        .map_err(cue_error)?;
        let _ = command.arg(scope);
    }
    let rendered = command
        .output()
        .map_err(|error| cue_error(format!("could not run CUE {terminal} renderer: {error}")))?;
    if !rendered.status.success() {
        if scoped_markdown {
            // Report the first structural path, not a potentially large set
            // of CUE disjunction alternatives and temporary source paths.
            let diagnostic = String::from_utf8_lossy(&rendered.stderr)
                .lines()
                .next()
                .unwrap_or("no evaluator diagnostic")
                .chars()
                .take(512)
                .collect::<String>();
            return Err(cue_error(format!(
                "Scoped stock Markdown refused: {diagnostic}"
            )));
        }
        return Err(cue_error(format!(
            "CUE {terminal} renderer failed: {}",
            String::from_utf8_lossy(&rendered.stderr).trim()
        )));
    }
    if scoped_markdown && (!rendered.stderr.is_empty() || !rendered.stdout.ends_with(b"\n")) {
        return Err(cue_error(
            "scoped CUE Markdown renderer returned an incomplete report",
        ));
    }
    let Some(directory) = output else {
        return io::stdout()
            .lock()
            .write_all(&rendered.stdout)
            .map_err(cue_error);
    };
    // The stock console adds one trailing newline to the report; the file does not.
    let bytes = rendered
        .stdout
        .strip_suffix(b"\n")
        .ok_or_else(|| cue_error(format!("CUE {terminal} renderer returned incomplete text")))?;
    fs::create_dir_all(directory).map_err(|error| Error::OutputWrite {
        path: directory.to_path_buf(),
        error: error.to_string(),
    })?;
    let file = directory.join(format.filename());
    fs::write(&file, bytes).map_err(|error| Error::OutputWrite {
        path: file,
        error: error.to_string(),
    })?;
    Ok(())
}

fn cue_diff(
    head: &[PathBuf],
    baseline: &[PathBuf],
    output: Option<&Path>,
    format: CueDiffFormat,
) -> Result<ExitDirectives, DiagnosticMessages> {
    let input = (
        "diff_input.cue",
        include_str!("../../cue-native/diff-input.cue"),
    );
    let baseline = CueRegistry::snapshot(baseline, None, &[input])?;
    let _ = baseline.validate()?;
    let baseline_json: serde_json::Value = baseline.export("diffInput")?;
    let projection = format!("package registry\ndiffBaseline: {baseline_json}\n");
    let mut projections = vec![
        input,
        ("diff_baseline.cue", &projection),
        (
            "diff_json.cue",
            include_str!("../../cue-native/diff-json.cue"),
        ),
    ];
    let text_projection = format.text_projection();
    if let Some((name, source, _)) = text_projection {
        projections.push((name, source));
    }
    let head = CueRegistry::snapshot(head, None, &projections)?;
    let warnings = head.validate()?;
    let mut data = if let Some((_, _, expression)) = text_projection {
        head.export::<String>(expression)?.into_bytes()
    } else {
        head.export_raw("diffJSON", "json")?
    };
    if output.is_none() && text_projection.is_some() {
        // Stock Weaver's console processor terminates the rendered report.
        data.push(b'\n');
    }
    write_native_view(output, format.filename(), &data)?;
    Ok(ExitDirectives {
        exit_code: 0,
        warnings,
    })
}

fn write_native_view(
    output: Option<&Path>,
    name: &str,
    data: &[u8],
) -> Result<(), DiagnosticMessages> {
    if let Some(dir) = output {
        let write_error = |path: &Path, error: io::Error| Error::OutputWrite {
            path: path.to_path_buf(),
            error: error.to_string(),
        };
        fs::create_dir_all(dir).map_err(|e| write_error(dir, e))?;
        let path = dir.join(name);
        fs::File::create_new(&path)
            .and_then(|mut file| file.write_all(data))
            .map_err(|e| write_error(&path, e))?;
    } else {
        io::stdout().lock().write_all(data).map_err(cue_error)?;
    }
    Ok(())
}

fn write_atomic_native_view(
    output: Option<&Path>,
    name: &str,
    data: &[u8],
) -> Result<(), DiagnosticMessages> {
    if let Some(dir) = output {
        let write_error = |path: &Path, error: io::Error| Error::OutputWrite {
            path: path.to_path_buf(),
            error: error.to_string(),
        };
        fs::create_dir_all(dir).map_err(|error| write_error(dir, error))?;
        let path = dir.join(name);
        let mut pending =
            tempfile::NamedTempFile::new_in(dir).map_err(|error| write_error(dir, error))?;
        pending
            .write_all(data)
            .map_err(|error| write_error(&path, error))?;
        let _ = pending
            .persist_noclobber(&path)
            .map_err(|error| write_error(&path, error.error))?;
    } else {
        write_native_view(None, name, data)?;
    }
    Ok(())
}

fn read_evolution_json(path: &Path) -> Result<String, DiagnosticMessages> {
    let meta = fs::metadata(path).map_err(|e| cue_error(format!("{}: {e}", path.display())))?;
    if !meta.is_file() {
        return Err(cue_error(format!(
            "expected a regular JSON file: {}",
            path.display()
        )));
    }
    fs::read_to_string(path).map_err(|e| cue_error(format!("{}: {e}", path.display())))
}

fn evolution_snapshot(registry: &CueRegistry) -> Result<String, DiagnosticMessages> {
    String::from_utf8(registry.export_raw("resolvedRegistry", "json")?).map_err(cue_error)
}

fn evaluate_evolution(
    baseline: &str,
    head: &str,
    mapping: &str,
    record: Option<&str>,
    cohort: Option<&str>,
    batch: Option<&str>,
) -> Result<(Vec<u8>, &'static str), DiagnosticMessages> {
    // Pass only canonical snapshots and JSON text via escaped CUE literals.
    // Rust must not decode payload numbers using an f64-backed value.
    let json_literal = |value: &str| serde_json::to_string(value).map_err(cue_error);
    let mut input = format!(
        "package registry\nimport \"encoding/json\"\nevolutionBaseline: json.Unmarshal({})\nevolutionHead: json.Unmarshal({})\nevolutionMapping: json.Unmarshal({})\n",
        json_literal(baseline)?,
        json_literal(head)?,
        json_literal(mapping)?,
    );
    let (expression, filename) = if let Some(file) = batch {
        use std::fmt::Write as _;
        writeln!(
            input,
            "evolutionBatch: json.Unmarshal({})",
            json_literal(file)?,
        )
        .map_err(cue_error)?;
        ("evolvedMetricBatch", "evolved-metric-batch.json")
    } else if let Some(file) = cohort {
        use std::fmt::Write as _;
        writeln!(
            input,
            "evolutionCohortInput: json.Unmarshal({}) & close({{inventory!: _, scans!: _}})\nrollbackInventory: evolutionCohortInput.inventory\nrollbackScans: evolutionCohortInput.scans",
            json_literal(file)?,
        )
        .map_err(cue_error)?;
        (
            "rollbackCohortAssessment",
            "rollback-cohort-assessment.json",
        )
    } else if let Some(file) = record {
        use std::fmt::Write as _;
        writeln!(
            input,
            "evolutionRecordInput: json.Unmarshal({})",
            json_literal(file)?,
        )
        .map_err(cue_error)?;
        ("evolvedMetric", "evolved-metric.json")
    } else {
        ("evolutionPlan", "evolution-plan.json")
    };
    let mut overlays = vec![
        (
            "evolution.cue",
            include_str!("../../cue-native/evolution.cue"),
        ),
        (
            "evolution_projection_seed.cue",
            include_str!("../../cue-native/evolution-projection-seed.cue"),
        ),
        ("evolution_input.cue", input.as_str()),
    ];
    if cohort.is_some() {
        overlays.push((
            "evolution_cohort.cue",
            include_str!("../../cue-native/evolution-cohort.cue"),
        ));
    }
    if batch.is_some() {
        overlays.push((
            "evolution_batch.cue",
            include_str!("../../cue-native/evolution-batch.cue"),
        ));
    }
    let evaluator = CueRegistry::snapshot(&[], None, &overlays)?;
    let _ = evaluator.validate()?;
    let (expression, filename) = if record.is_some()
        && evaluator.export::<String>("evolutionRecordRoute")? == "span_attribute_rename"
    {
        ("evolvedSpan", "evolved-span.json")
    } else {
        (expression, filename)
    };
    Ok((evaluator.export_raw(expression, "json")?, filename))
}

fn cue_evolution(
    baseline: &[PathBuf],
    head: &[PathBuf],
    mapping: &Path,
    record: Option<&Path>,
    cohort: Option<&Path>,
    batch: Option<&Path>,
    output: Option<&Path>,
) -> Result<ExitDirectives, DiagnosticMessages> {
    let baseline = CueRegistry::snapshot(baseline, None, &[])?;
    let _ = baseline.validate()?;
    let head = CueRegistry::snapshot(head, None, &[])?;
    let warnings = head.validate()?;
    let (data, filename) = evaluate_evolution(
        &evolution_snapshot(&baseline)?,
        &evolution_snapshot(&head)?,
        &read_evolution_json(mapping)?,
        record.map(read_evolution_json).transpose()?.as_deref(),
        cohort.map(read_evolution_json).transpose()?.as_deref(),
        batch.map(read_evolution_json).transpose()?.as_deref(),
    )?;
    if filename == "evolved-span.json" {
        write_atomic_native_view(output, filename, &data)?;
    } else {
        write_native_view(output, filename, &data)?;
    }
    Ok(ExitDirectives {
        exit_code: 0,
        warnings,
    })
}

#[derive(Clone, Copy, PartialEq, Eq, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
enum EvolutionDirection {
    Forward,
    Reverse,
}

#[derive(serde::Deserialize)]
struct EvolutionBatchRoute {
    direction: EvolutionDirection,
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "snake_case")]
enum CompositionMode {
    Reversible,
    ConditionallyReversible,
    RolloutOnly,
}

fn check_composition(
    first_plan: Vec<u8>,
    next_plan: Vec<u8>,
) -> Result<CompositionMode, DiagnosticMessages> {
    let json_literal = |data: Vec<u8>| {
        let text = String::from_utf8(data).map_err(cue_error)?;
        serde_json::to_string(&text).map_err(cue_error)
    };
    let input = format!(
        "package registry\nimport \"encoding/json\"\n_first: json.Unmarshal({})\n_next: json.Unmarshal({})\n",
        json_literal(first_plan)?,
        json_literal(next_plan)?,
    );
    let overlays = [
        (
            "evolution_projection_seed.cue",
            include_str!("../../cue-native/evolution-projection-seed.cue"),
        ),
        (
            "evolution_composition.cue",
            include_str!("../../cue-native/evolution-composition.cue"),
        ),
        ("composition_input.cue", input.as_str()),
    ];
    let evaluator = CueRegistry::snapshot(&[], None, &overlays)?;
    let _ = evaluator.validate()?;
    serde_json::from_slice(&evaluator.export_raw("compositionMode", "json")?).map_err(cue_error)
}

fn label_evolution_error(stage: &str, error: DiagnosticMessages) -> DiagnosticMessages {
    let mut context = cue_error(format!("composed evolution {stage}"));
    context.extend(error);
    context
}

fn cue_composed_evolution(
    baseline: &[PathBuf],
    middle: &Path,
    head: &[PathBuf],
    mappings: (&Path, &Path),
    batch: (&Path, Option<EvolutionDirection>),
    output: Option<&Path>,
) -> Result<ExitDirectives, DiagnosticMessages> {
    let baseline = CueRegistry::snapshot(baseline, None, &[])?;
    let _ = baseline.validate()?;
    let middle = CueRegistry::snapshot(std::slice::from_ref(&middle.to_path_buf()), None, &[])?;
    let _ = middle.validate()?;
    let head = CueRegistry::snapshot(head, None, &[])?;
    let warnings = head.validate()?;
    let baseline = evolution_snapshot(&baseline)?;
    let middle = evolution_snapshot(&middle)?;
    let head = evolution_snapshot(&head)?;
    let first_map = read_evolution_json(mappings.0)?;
    let next_map = read_evolution_json(mappings.1)?;
    let (batch_path, direction) = batch;
    let first_edge = (&baseline[..], &middle[..], &first_map[..]);
    let next_edge = (&middle[..], &head[..], &next_map[..]);

    // Both plans use the exact same staged middle snapshot. Validate the
    // declared edges before reading any records, even when traversing reverse.
    let plan = |edge: (&str, &str, &str), stage| {
        evaluate_evolution(edge.0, edge.1, edge.2, None, None, None)
            .map(|(data, _)| data)
            .map_err(|error| label_evolution_error(stage, error))
    };
    let first_plan = plan(first_edge, "first-edge preflight failed")?;
    let next_plan = plan(next_edge, "second-edge preflight failed")?;
    let mode = check_composition(first_plan, next_plan)
        .map_err(|error| label_evolution_error("edge join preflight failed", error))?;
    let labels = match mode {
        CompositionMode::Reversible => {
            if direction.is_none() {
                return Err(cue_error(
                    "composed two-rename evolution requires explicit --cue-evolution-direction forward or reverse",
                ));
            }
            ("rename", "rename")
        }
        CompositionMode::ConditionallyReversible => ("gauge-width", "rename"),
        CompositionMode::RolloutOnly => {
            if direction != Some(EvolutionDirection::Forward) {
                return Err(cue_error(
                    "rollout-only composed evolution has no rollback; explicitly select --cue-evolution-direction forward",
                ));
            }
            ("rename", "histogram-coarsening")
        }
    };
    let batch = read_evolution_json(batch_path)?;
    // Only read routing metadata in Rust; CUE validates and transforms the
    // untouched numeric payloads, IDs, and every intermediate value.
    let route: EvolutionBatchRoute = serde_json::from_str(&batch).map_err(cue_error)?;
    if direction.is_some_and(|selected| selected != route.direction) {
        return Err(cue_error(
            "composed evolution batch direction does not match the selected direction",
        ));
    }
    let (first, second) = match route.direction {
        EvolutionDirection::Forward => ((first_edge, labels.0), (next_edge, labels.1)),
        EvolutionDirection::Reverse => ((next_edge, labels.1), (first_edge, labels.0)),
    };
    let apply = |step: ((&str, &str, &str), &str), data| {
        let ((before, after, mapping), label) = step;
        evaluate_evolution(before, after, mapping, None, None, Some(data))
            .map_err(|error| label_evolution_error(&format!("{label} batch edge failed"), error))
    };
    let (intermediate, _) = apply(first, &batch)?;
    let intermediate = String::from_utf8(intermediate).map_err(cue_error)?;
    let (data, name) = apply(second, &intermediate)?;
    // Evaluate both edges before opening an output. For a file destination,
    // also stage its bytes before publishing the single no-clobber artifact.
    write_atomic_native_view(output, name, &data)?;
    Ok(ExitDirectives {
        exit_code: 0,
        warnings,
    })
}

/// Generate a diff between two versions of a semantic convention registry.
pub(crate) fn command(
    args: &RegistryDiffArgs,
    cfg: Option<&WeaverConfig>,
    vdir_loader: &VirtualDirectoryLoader,
) -> Result<ExitDirectives, DiagnosticMessages> {
    let cmd_config = load_config(args, cfg)?;
    let config = &cmd_config.config;
    if args.cue_stock_markdown {
        if args.registry.v2 != Some(true)
            || args.format.as_deref() != Some("markdown")
            || !matches!(
                &args.registry.registry,
                Some(VirtualDirectoryPath::LocalFolder { .. })
            )
            || !matches!(
                &args.baseline_registry,
                Some(VirtualDirectoryPath::LocalFolder { .. })
            )
            || weaver_common::diagnostic::is_future_mode_enabled()
            || args.registry.follow_symlinks.is_some()
            || args.registry.include_unreferenced.is_some()
            || args.cue_pinned_role_evolution
            || config.cue_file.is_some()
            || config.cue_baseline_file.is_some()
            || config.cue_evolution_map.is_some()
            || config.cue_evolution_middle_file.is_some()
            || config.cue_evolution_next_map.is_some()
            || config.cue_evolution_direction.is_some()
            || config.cue_evolution_record.is_some()
            || config.cue_evolution_cohort.is_some()
            || config.cue_evolution_batch.is_some()
            || config.output.is_some()
            || cfg.is_some_and(|cfg| {
                cfg.registry.path.is_some()
                    || cfg.registry.follow_symlinks.is_some()
                    || cfg.registry.include_unreferenced.is_some()
                    || cfg.resolve != Default::default()
            })
        {
            return Err(cue_error(
                "scoped CUE Markdown requires explicit local V2 registries and --format markdown, with no alternate resolution or output path",
            ));
        }
        if config.templates != Path::new("diff_templates")
            || !is_ordinary_markdown_target(args, cfg)
        {
            return Err(cue_error("scoped CUE Markdown refuses template overrides"));
        }
        match config.templates.join("markdown").symlink_metadata() {
            Err(error) if error.kind() == ErrorKind::NotFound => {}
            _ => {
                return Err(cue_error(
                    "scoped CUE Markdown refuses ambient template overrides",
                ))
            }
        }
    }
    if args.cue_pinned_role_evolution {
        let Some(mapping) = config.cue_evolution_map.as_deref() else {
            return Err(cue_error(
                "pinned role evolution requires --cue-evolution-map",
            ));
        };
        if args.registry.v2 != Some(true)
            || weaver_common::diagnostic::is_future_mode_enabled()
            || config.format != "json"
            || args.registry.registry.is_some()
            || args.registry.follow_symlinks.is_some()
            || args.registry.include_unreferenced.is_some()
            || args.baseline_registry.is_some()
            || config.cue_file.is_some()
            || config.cue_baseline_file.is_some()
            || config.cue_evolution_middle_file.is_some()
            || config.cue_evolution_next_map.is_some()
            || config.cue_evolution_direction.is_some()
            || config.cue_evolution_cohort.is_some()
            || config.cue_evolution_batch.is_some()
            || config.output.is_some()
            || args.templates.is_some()
            || config.templates != Path::new("diff_templates")
            || cfg.is_some_and(|cfg| {
                cfg.registry.path.is_some()
                    || cfg.registry.follow_symlinks.is_some()
                    || cfg.registry.include_unreferenced.is_some()
                    || cfg.template != Default::default()
            })
        {
            return Err(cue_error(
                "pinned role evolution requires --v2 --format json and cannot use registry snapshots, templates, batches, cohorts, future mode, or an output path",
            ));
        }
        return role_evolution::run(mapping, config.cue_evolution_record.as_deref());
    }
    let composed =
        config.cue_evolution_middle_file.is_some() || config.cue_evolution_next_map.is_some();
    if composed
        && (config.cue_evolution_middle_file.is_none()
            || config.cue_evolution_next_map.is_none()
            || config.cue_evolution_map.is_none()
            || config.cue_evolution_batch.is_none())
    {
        return Err(cue_error(
            "composed evolution requires --cue-evolution-middle-file, --cue-evolution-next-map, --cue-evolution-map and --cue-evolution-batch",
        ));
    }
    let direction = match config.cue_evolution_direction.as_deref() {
        None => None,
        Some("forward") if composed => Some(EvolutionDirection::Forward),
        Some("reverse") if composed => Some(EvolutionDirection::Reverse),
        Some(_) => {
            return Err(cue_error(
                "--cue-evolution-direction requires a composed batch and must be forward or reverse",
            ));
        }
    };
    if config.cue_evolution_record.is_some() && config.cue_evolution_map.is_none() {
        return Err(cue_error(
            "--cue-evolution-record requires --cue-evolution-map",
        ));
    }
    if config.cue_evolution_cohort.is_some() {
        if config.cue_evolution_map.is_none() {
            return Err(cue_error(
                "--cue-evolution-cohort requires --cue-evolution-map",
            ));
        }
        if config.cue_evolution_record.is_some() {
            return Err(cue_error(
                "--cue-evolution-cohort conflicts with --cue-evolution-record",
            ));
        }
    }
    if config.cue_evolution_batch.is_some() {
        if config.cue_evolution_map.is_none() {
            return Err(cue_error(
                "--cue-evolution-batch requires --cue-evolution-map",
            ));
        }
        if config.cue_evolution_record.is_some() || config.cue_evolution_cohort.is_some() {
            return Err(cue_error(
                "--cue-evolution-batch conflicts with --cue-evolution-record and --cue-evolution-cohort",
            ));
        }
    }
    if config.cue_file.is_some()
        || config.cue_baseline_file.is_some()
        || config.cue_evolution_map.is_some()
    {
        let (Some(head), Some(baseline)) = (&config.cue_file, &config.cue_baseline_file) else {
            return Err(cue_error(
                "native diff requires --cue-file and --cue-baseline-file",
            ));
        };
        guard_cue_inputs(head, cmd_config.registry.v2, &args.registry, cfg)?;
        if baseline.is_empty() || args.baseline_registry.is_some() {
            return Err(cue_error(
                "native diff requires a separate CUE baseline, not --baseline-registry",
            ));
        }
        let format = CueDiffFormat::parse(&config.format).ok_or_else(|| {
            cue_error("native diff supports --format ansi, ansi-stats, json or markdown")
        })?;
        if args.templates.is_some()
            || config.templates != Path::new("diff_templates")
            || cfg.is_some_and(|c| c.template != Default::default())
        {
            return Err(cue_error("native diff does not support legacy templates"));
        }
        if let Some(mapping) = config.cue_evolution_map.as_deref() {
            if !matches!(format, CueDiffFormat::Json) {
                return Err(cue_error("CUE evolution requires --format json"));
            }
            if let (Some(middle), Some(next), Some(batch)) = (
                config.cue_evolution_middle_file.as_deref(),
                config.cue_evolution_next_map.as_deref(),
                config.cue_evolution_batch.as_deref(),
            ) {
                return cue_composed_evolution(
                    baseline,
                    middle,
                    head,
                    (mapping, next),
                    (batch, direction),
                    config.output.as_deref(),
                );
            }
            return cue_evolution(
                baseline,
                head,
                mapping,
                config.cue_evolution_record.as_deref(),
                config.cue_evolution_cohort.as_deref(),
                config.cue_evolution_batch.as_deref(),
                config.output.as_deref(),
            );
        }
        return cue_diff(head, baseline, config.output.as_deref(), format);
    }
    let build_legacy_output = || {
        OutputProcessor::new(
            &config.format,
            "diff",
            #[cfg(feature = "legacy-jinja")]
            Some(&DEFAULT_DIFF_TEMPLATES),
            #[cfg(not(feature = "legacy-jinja"))]
            None,
            // Keep matching external overrides visible so disabled builds do
            // not silently replace a requested renderer with builtin JSON.
            Some(config.templates.clone()),
            OutputTarget::from_optional_dir(config.output.as_ref()),
            Params::default(),
        )
    };
    // Never discard an explicit or ambient template when Jinja is absent.
    let builtin_v2_report = cfg!(not(feature = "legacy-jinja"))
        && cmd_config.registry.v2
        && config.templates == Path::new("diff_templates")
        && !config.templates.join(&config.format).exists();
    let native_legacy_text = if args.cue_stock_markdown {
        Some(CueDiffFormat::Markdown)
    } else {
        builtin_v2_report
            .then(|| CueDiffFormat::parse(&config.format))
            .flatten()
            .filter(|format| match format {
                CueDiffFormat::Ansi | CueDiffFormat::AnsiStats => true,
                CueDiffFormat::Markdown => is_ordinary_markdown_target(args, cfg),
                CueDiffFormat::Json => false,
            })
    };
    let preflight_output = if cfg!(not(feature = "legacy-jinja")) && native_legacy_text.is_none() {
        Some(build_legacy_output()?)
    } else {
        None
    };
    let baseline = args
        .baseline_registry
        .as_ref()
        .ok_or_else(|| cue_error("--baseline-registry is required for legacy diff"))?;
    let mut diag_msgs = DiagnosticMessages::empty();
    let weaver = WeaverEngine::new(
        &cmd_config.registry,
        &cmd_config.policy,
        &cmd_config.resolve,
        vdir_loader,
    );

    info!("Weaver Registry Diff");
    info!("Checking registry `{}`", cmd_config.registry.registry);

    let registry_path = cmd_config.registry.registry.clone();
    let main_registry_repo =
        RegistryRepo::try_new_with_loader(None, &registry_path, &mut vec![], vdir_loader)?;
    let baseline_registry_repo =
        RegistryRepo::try_new_with_loader(None, baseline, &mut vec![], vdir_loader)?;

    let main_resolved = weaver.load_and_resolve_repo(main_registry_repo, &mut diag_msgs)?;
    let baseline_resolved = weaver.load_and_resolve_repo(baseline_registry_repo, &mut diag_msgs)?;
    let diff = main_resolved
        .diff(&baseline_resolved)
        .map_err(DiagnosticMessages::from_error)?;

    if diag_msgs.has_error() {
        return Err(diag_msgs);
    }

    if let Some(format) = native_legacy_text {
        let crate::weaver::DiffResult::V2(diff) = &diff else {
            let message = if matches!(format, CueDiffFormat::Markdown) {
                "builtin Markdown format requires a V2 registry diff"
            } else {
                "builtin ANSI formats require a V2 registry diff"
            };
            return Err(cue_error(message));
        };
        render_legacy_v2_builtin_text(
            &diff.as_template_context(),
            format,
            config.output.as_deref(),
            args.cue_stock_markdown,
        )?;
        return Ok(ExitDirectives {
            exit_code: 0,
            warnings: None,
        });
    }

    let mut output = match preflight_output {
        Some(output) => output,
        None => build_legacy_output()?,
    };

    match diff {
        crate::weaver::DiffResult::V1(d) => output.generate(d.as_template_context()),
        crate::weaver::DiffResult::V2(d) => output.generate(&d.as_template_context()),
    }
    .map_err(DiagnosticMessages::from)?;

    Ok(ExitDirectives {
        exit_code: 0,
        warnings: None,
    })
}

#[cfg(test)]
mod tests {
    use crate::cli::{Cli, Commands};
    use crate::registry::diff::RegistryDiffArgs;
    use crate::registry::{
        semconv_registry, RegistryArgs, RegistryCommand, RegistrySubCommand, VirtualDirectoryPath,
    };
    use crate::run_command;
    use std::fs::OpenOptions;
    use weaver_common::vdir::VirtualDirectoryLoader;
    use weaver_version::schema_changes::SchemaChanges;

    #[test]
    fn test_config_cli_consistency() {
        use crate::registry::tests::assert_config_cli_consistency;
        assert_config_cli_consistency::<RegistryDiffArgs>();
    }

    #[test]
    fn test_registry_diff_exit_code() {
        let cli = Cli {
            debug: 0,
            quiet: false,
            future: false,
            allow_git_credentials: false,
            config: None,
            vdir_max_size: None,
            vdir_max_archive_files: None,
            command: Some(Commands::Registry(RegistryCommand {
                command: RegistrySubCommand::Diff(RegistryDiffArgs {
                    registry: RegistryArgs {
                        registry: Some(VirtualDirectoryPath::LocalFolder {
                            path: "tests/diff/registry_head/".to_owned(),
                        }),
                        ..Default::default()
                    },
                    baseline_registry: Some(VirtualDirectoryPath::LocalFolder {
                        path: "tests/diff/registry_baseline/".to_owned(),
                    }),
                    cue_file: None,
                    cue_baseline_file: None,
                    cue_evolution_map: None,
                    cue_pinned_role_evolution: false,
                    cue_stock_markdown: false,
                    cue_evolution_middle_file: None,
                    cue_evolution_next_map: None,
                    cue_evolution_direction: None,
                    cue_evolution_record: None,
                    cue_evolution_cohort: None,
                    cue_evolution_batch: None,
                    format: Some("json".to_owned()),
                    templates: None,
                    output: None,
                    diagnostic: Default::default(),
                }),
            })),
        };

        let exit_directive = run_command(&cli);
        // The command should succeed.
        assert_eq!(exit_directive.exit_code, 0);
    }

    #[test]
    fn test_registry_diff_cmd() {
        let temp_dir = tempfile::Builder::new()
            .prefix("output")
            .tempdir()
            .expect("Failed to create temp file");

        let registry_cmd = RegistryCommand {
            command: RegistrySubCommand::Diff(RegistryDiffArgs {
                registry: RegistryArgs {
                    registry: Some(VirtualDirectoryPath::LocalFolder {
                        path: "tests/diff/registry_head/".to_owned(),
                    }),
                    ..Default::default()
                },
                baseline_registry: Some(VirtualDirectoryPath::LocalFolder {
                    path: "tests/diff/registry_baseline/".to_owned(),
                }),
                cue_file: None,
                cue_baseline_file: None,
                cue_evolution_map: None,
                cue_pinned_role_evolution: false,
                cue_stock_markdown: false,
                cue_evolution_middle_file: None,
                cue_evolution_next_map: None,
                cue_evolution_direction: None,
                cue_evolution_record: None,
                cue_evolution_cohort: None,
                cue_evolution_batch: None,
                format: Some("json".to_owned()),
                templates: None,
                output: Some(temp_dir.path().to_path_buf()),
                diagnostic: Default::default(),
            }),
        };

        let cmd_result =
            semconv_registry(&registry_cmd, None, &VirtualDirectoryLoader::new(), false);
        assert_eq!(
            cmd_result
                .command_result
                .expect("Command should complete successfully")
                .exit_code,
            0
        );

        // Read the output file and check that it contains the expected JSON.
        let output_file = temp_dir.path().join("diff.json");
        let schema_changes: SchemaChanges = {
            let file = OpenOptions::new()
                .read(true)
                .open(&output_file)
                .expect("Failed to open file");
            serde_json::from_reader(file).expect("Failed to parse JSON")
        };
        // Note: span differences have disappeared.
        assert_eq!(
            schema_changes.count_changes(),
            25,
            "Expected 25 total changes in {:?}",
            schema_changes
        );
        assert_eq!(schema_changes.count_registry_attribute_changes(), 5);
        assert_eq!(schema_changes.count_added_registry_attributes(), 1);
        assert_eq!(schema_changes.count_removed_registry_attributes(), 1);
        assert_eq!(schema_changes.count_obsoleted_registry_attributes(), 1);
        assert_eq!(schema_changes.count_uncategorized_registry_attributes(), 1);
        assert_eq!(schema_changes.count_renamed_registry_attributes(), 1);
        assert_eq!(schema_changes.count_metric_changes(), 5);
        assert_eq!(schema_changes.count_span_changes(), 5);
        assert_eq!(schema_changes.count_event_changes(), 5);
        assert_eq!(schema_changes.count_resource_changes(), 5);
    }
}
