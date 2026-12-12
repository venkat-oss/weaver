// SPDX-License-Identifier: Apache-2.0

//! Generate artifacts for a semantic convention registry.

use std::collections::BTreeMap;
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::Command;

use clap::Args;
use log::info;
use serde_json::Value;

use weaver_common::diagnostic::DiagnosticMessages;
use weaver_common::log_success;
use weaver_forge::config::{Params, WeaverConfig};
use weaver_forge::file_loader::{FileLoader, FileSystemFileLoader};
use weaver_forge::{OutputProcessor, OutputTarget};

use crate::registry::cue::{cue_error, guard_cue_registry, CueRegistry};
use crate::registry::{load_config, Error, PolicyArgs, RegistryArgs};
use crate::weaver::WeaverEngine;
use crate::{DiagnosticArgs, ExitDirectives};
use weaver_common::vdir::{VirtualDirectory, VirtualDirectoryLoader, VirtualDirectoryPath};
use weaver_config::{WeaverCommand, WeaverConfig as ProjectWeaverConfig};
use weaver_macros::weaver_command;

/// Generate artifacts from a semantic convention registry.
#[weaver_command(section = "generate")]
#[derive(Debug, Args, WeaverCommand)]
pub struct RegistryGenerateArgs {
    /// Target to generate the artifacts for.
    #[config_only(default = "")]
    pub target: Option<String>,

    /// Path to the directory where the generated artifacts will be saved.
    /// Default is the `output` directory.
    #[config_only(default = "output")]
    pub output: Option<PathBuf>,

    /// Path to the directory where the templates are located.
    /// Default is the `templates` directory.
    #[arg(short = 't', long)]
    #[config(default = "templates")]
    pub templates: Option<String>,

    /// List of `weaver.yaml` configuration files to use. When there is a conflict, the last one
    /// will override the previous ones for the keys that are defined in both.
    #[arg(short = 'c', long)]
    pub template_config: Option<Vec<PathBuf>>,

    /// Parameters key=value, defined in the command line, to pass to the templates.
    /// The value must be a valid YAML value.
    #[arg(short = 'D', long, value_parser = parse_key_val)]
    pub param: Option<Vec<(String, Value)>>,

    /// Parameters, defined in a YAML file, to pass to the templates.
    #[arg(long)]
    pub params: Option<PathBuf>,

    /// Parameters to specify the semantic convention registry
    #[command(flatten)]
    #[shared(registry)]
    registry: RegistryArgs,

    /// Standalone registry source for CUE generation targets. Can be repeated.
    #[arg(long, conflicts_with = "registry")]
    #[config]
    cue_file: Option<Vec<PathBuf>>,

    /// CUE policy for CUE generation targets, instead of Rego.
    #[arg(long)]
    #[config]
    cue_policy_file: Option<PathBuf>,

    /// Policy parameters
    #[command(flatten)]
    #[shared(policy)]
    policy: PolicyArgs,

    /// Enable the most recent validation rules for the semconv registry. It is recommended
    /// to enable this flag when checking a new registry.
    #[arg(long, default_value = "false")]
    pub future: bool,

    /// Parameters to specify the diagnostic format.
    #[command(flatten)]
    #[shared(diagnostic)]
    pub diagnostic: DiagnosticArgs,
}

/// Utility function to parse key-value pairs from the command line.
pub(crate) fn parse_key_val(s: &str) -> Result<(String, Value), Error> {
    let pos = s.find('=').ok_or_else(|| Error::InvalidParam {
        param: s.to_owned(),
        error: "A valid parameter definition is `--param <name>=<yaml-value>`".to_owned(),
    })?;
    let value = serde_saphyr::from_str(&s[pos + 1..]).map_err(|e| Error::InvalidParam {
        param: s.to_owned(),
        error: format!("A valid parameter definition is `--param <name>=<yaml-value>`. Error: {e}"),
    })?;
    Ok((s[..pos].to_string(), value))
}

pub(crate) fn cue_markdown_projections(
    include_registry: bool,
) -> Vec<(&'static str, &'static str)> {
    let mut projections = vec![(
        "metric_markdown.cue",
        include_str!("../../cue-native/metric-markdown.cue"),
    )];
    if include_registry {
        projections.push((
            "markdown_links.cue",
            include_str!("../../cue-native/markdown-links.cue"),
        ));
        projections.push((
            "registry_markdown.cue",
            include_str!("../../cue-native/registry-markdown.cue"),
        ));
    }
    projections
}

pub(crate) const CUE_OTEL_SPAN_MARKDOWN: &str = "cue-otel-span-markdown";

pub(crate) const CUE_OTEL_EVENT_MARKDOWN: &str = "cue-otel-event-markdown";

pub(crate) const CUE_OTEL_ENTITY_MARKDOWN: &str = "cue-otel-entity-markdown";

const CUE_OTEL_ATTRIBUTE_MARKDOWN: &str = "cue-otel-attribute-markdown";
const CUE_OTEL_METRIC_MARKDOWN: &str = "cue-otel-metric-markdown";
pub(crate) const CUE_OTEL_SIGNALS_MARKDOWN: &str = "cue-otel-signals-markdown";
const CUE_GROUPED_ATTRIBUTES: &str = "cue-grouped-attributes";
const CUE_LOCAL_ATTRIBUTES: &str = "cue-local-attributes";
const CUE_LOCAL_CONDITIONAL_MARKDOWN: &str = "cue-local-conditional-markdown";
const CUE_LOCAL_TEXT_MARKDOWN: &str = "cue-local-text-markdown";
const CUE_LOCAL_SCHEMA_URL_TEXT: &str = "cue-local-schema-url-text";
const CUE_LOCAL_FLAT_FILES: &str = "cue-local-flat-files";
const CUE_LOCAL_ATTRIBUTE_TREE: &str = "cue-local-attribute-tree";
const CUE_LOCAL_METRIC_TREE: &str = "cue-local-metric-tree";
const CUE_LOCAL_RUST_ATTRIBUTE_INDEX: &str = "cue-local-rust-attribute-index";
const CUE_LOCAL_RUST_METRIC_INDEX: &str = "cue-local-rust-metric-index";
const CUE_LOCAL_RUST_ATTRIBUTE_NAMESPACE: &str = "cue-local-rust-attribute-namespace";
const CUE_LOCAL_ENTITY_IDENTITY: &str = "cue-local-entity-identity";

pub(crate) fn cue_otel_event_projections() -> Vec<(&'static str, &'static str)> {
    // The shared table/title helpers live with the span body. Do not add span
    // pages here: their scoped registry guard refuses event registries.
    let mut projections = cue_otel_span_projections();
    projections.push((
        "otel_event_markdown.cue",
        include_str!("../../cue-native/otel-event-markdown.cue"),
    ));
    projections
}

pub(crate) fn cue_otel_entity_projections() -> Vec<(&'static str, &'static str)> {
    let mut projections = cue_otel_span_projections();
    projections.push((
        "otel_entity_markdown.cue",
        include_str!("../../cue-native/otel-entity-markdown.cue"),
    ));
    projections
}

pub(crate) fn cue_otel_span_projections() -> Vec<(&'static str, &'static str)> {
    let mut projections = cue_markdown_projections(true);
    projections.push((
        "otel_span_markdown.cue",
        include_str!("../../cue-native/otel-span-markdown.cue"),
    ));
    projections
}

#[derive(Default, serde::Deserialize)]
struct MarkdownPages {
    attributes: BTreeMap<String, String>,
    metrics: BTreeMap<String, String>,
    index: Option<String>,
}

#[derive(serde::Deserialize)]
struct OtelSpanPages {
    index: String,
    namespaces: BTreeMap<String, OtelNamespacePages>,
}

#[derive(serde::Deserialize)]
struct OtelNamespacePages {
    readme: String,
    spans: Option<String>,
}

#[derive(serde::Deserialize)]
struct OtelMixedPages {
    index: String,
    namespaces: BTreeMap<String, BTreeMap<String, String>>,
}

struct MarkdownTree {
    index: Option<(&'static str, String)>,
    directories: BTreeMap<String, BTreeMap<String, String>>,
}

fn safe_namespace(key: &str) -> bool {
    key.as_bytes().first().is_some_and(u8::is_ascii_lowercase)
        && key
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit())
}

fn compact_markdown_tree(
    pages: MarkdownPages,
    include_index: bool,
) -> Result<MarkdownTree, DiagnosticMessages> {
    // Treat the projection's keys as data, not arbitrary output paths.
    if (!include_index && pages.metrics.is_empty())
        || !pages
            .attributes
            .keys()
            .chain(pages.metrics.keys())
            .all(|key| safe_namespace(key))
    {
        return Err(cue_error(
            "expected non-empty Markdown with safe namespace names",
        ));
    }
    let directories = [("attributes", pages.attributes), ("metrics", pages.metrics)]
        .into_iter()
        .filter(|(_, pages)| !pages.is_empty())
        .map(|(dir, pages)| {
            (
                dir.to_owned(),
                pages
                    .into_iter()
                    .map(|(key, body)| (format!("{key}.md"), body))
                    .collect(),
            )
        })
        .collect();
    Ok(MarkdownTree {
        index: pages.index.map(|body| ("registry.md", body)),
        directories,
    })
}

fn otel_readme_markdown_tree(pages: OtelSpanPages) -> Result<MarkdownTree, DiagnosticMessages> {
    if pages.namespaces.is_empty() || !pages.namespaces.keys().all(|key| safe_namespace(key)) {
        return Err(cue_error(
            "expected non-empty OTel Markdown with safe namespace names",
        ));
    }
    let directories = pages
        .namespaces
        .into_iter()
        .map(|(namespace, page)| {
            let mut files = BTreeMap::from([("README.md".to_owned(), page.readme)]);
            if let Some(body) = page.spans {
                let _ = files.insert("spans.md".to_owned(), body);
            }
            (namespace, files)
        })
        .collect();
    Ok(MarkdownTree {
        index: Some(("README.md", pages.index)),
        directories,
    })
}

fn otel_mixed_markdown_tree(pages: OtelMixedPages) -> Result<MarkdownTree, DiagnosticMessages> {
    if pages.namespaces.is_empty()
        || !pages.namespaces.iter().all(|(name, files)| {
            safe_namespace(name)
                && files.contains_key("README.md")
                && files.keys().all(|file| {
                    matches!(
                        file.as_str(),
                        "README.md" | "spans.md" | "metrics.md" | "events.md" | "entities.md"
                    )
                })
        })
    {
        return Err(cue_error(
            "expected non-empty OTel Markdown with known paths",
        ));
    }
    Ok(MarkdownTree {
        index: Some(("README.md", pages.index)),
        directories: pages.namespaces,
    })
}

fn otel_signal_page_tree(
    pages: BTreeMap<String, String>,
    signal: &str,
    file_name: &str,
) -> Result<MarkdownTree, DiagnosticMessages> {
    if pages.is_empty() || !pages.keys().all(|key| safe_namespace(key)) {
        return Err(cue_error(format!(
            "expected non-empty OTel {signal} Markdown with safe namespace names"
        )));
    }
    Ok(MarkdownTree {
        index: None,
        directories: pages
            .into_iter()
            .map(|(namespace, body)| (namespace, BTreeMap::from([(file_name.to_owned(), body)])))
            .collect(),
    })
}

pub(super) enum MarkdownSource<'a> {
    CueFiles(&'a [PathBuf], Option<&'a Path>),
    LocalV2(&'a Path),
}

impl<'a> MarkdownSource<'a> {
    pub(super) fn local_v2(
        args: &'a RegistryArgs,
        registry: &weaver_config::EffectiveRegistryConfig,
        resolve: &weaver_config::EffectiveResolveConfig,
        cfg: Option<&ProjectWeaverConfig>,
    ) -> Result<Self, DiagnosticMessages> {
        let Some(VirtualDirectoryPath::LocalFolder { path }) = &args.registry else {
            return Err(cue_error(
                "local CUE Markdown requires an explicit -r local directory",
            ));
        };
        if !registry.v2
            || registry.follow_symlinks
            || registry.include_unreferenced
            || weaver_common::diagnostic::is_future_mode_enabled()
            || !resolve.schema_url_overrides.is_empty()
            || cfg.is_some_and(|c| !c.resolve.schema_url_overrides.is_empty())
        {
            return Err(cue_error(
                "local CUE Markdown requires --v2 and does not accept source or resolution overrides",
            ));
        }
        Ok(Self::LocalV2(Path::new(path)))
    }

    pub(super) fn snapshot(
        self,
        projections: &[(&str, &str)],
        validate_first: bool,
    ) -> Result<(CueRegistry, Option<DiagnosticMessages>), DiagnosticMessages> {
        let (mut cue, mut warnings, attach) = match self {
            Self::CueFiles(files, policy) => (
                CueRegistry::snapshot(
                    files,
                    policy,
                    if validate_first { &[] } else { projections },
                )?,
                DiagnosticMessages::empty(),
                validate_first,
            ),
            Self::LocalV2(path) => {
                let (cue, warnings) =
                    super::cue_directory_check::snapshot_local_without_policy(path)?;
                (cue, warnings, true)
            }
        };
        if let Some(extra) = cue.validate()? {
            warnings.extend(extra);
        }
        if attach {
            cue.attach_projections(projections)?;
        }
        Ok((cue, (!warnings.is_empty()).then_some(warnings)))
    }
}

#[expect(
    clippy::create_dir,
    reason = "reserve fresh output without overwriting"
)]
fn generate_cue_markdown(
    source: MarkdownSource<'_>,
    output: &Path,
    target: &str,
) -> Result<ExitDirectives, DiagnosticMessages> {
    let include_index = target != "cue-metric-markdown";
    let otel_span = target == CUE_OTEL_SPAN_MARKDOWN;
    let projections = if otel_span {
        let mut projections = cue_otel_span_projections();
        projections.push((
            "otel_span_pages.cue",
            include_str!("../../cue-native/otel-span-pages.cue"),
        ));
        projections
    } else if target == CUE_OTEL_SIGNALS_MARKDOWN {
        let mut projections = cue_otel_entity_projections();
        projections.extend([
            (
                "otel_event_markdown.cue",
                include_str!("../../cue-native/otel-event-markdown.cue"),
            ),
            (
                "otel_metric_markdown.cue",
                include_str!("../../cue-native/otel-metric-markdown.cue"),
            ),
            (
                "otel_attribute_pages.cue",
                include_str!("../../cue-native/otel-attribute-pages.cue"),
            ),
            (
                "otel_signals_markdown.cue",
                include_str!("../../cue-native/otel-signals-markdown.cue"),
            ),
        ]);
        projections
    } else if target == CUE_OTEL_ATTRIBUTE_MARKDOWN {
        let mut projections = cue_otel_entity_projections();
        projections.push((
            "otel_attribute_pages.cue",
            include_str!("../../cue-native/otel-attribute-pages.cue"),
        ));
        projections
    } else if target == CUE_OTEL_METRIC_MARKDOWN {
        let mut projections = cue_otel_span_projections();
        projections.push((
            "otel_metric_markdown.cue",
            include_str!("../../cue-native/otel-metric-markdown.cue"),
        ));
        projections
    } else if target == CUE_OTEL_EVENT_MARKDOWN {
        cue_otel_event_projections()
    } else if target == CUE_OTEL_ENTITY_MARKDOWN {
        cue_otel_entity_projections()
    } else {
        cue_markdown_projections(include_index)
    };
    let (cue, warnings) = source.snapshot(&projections, false)?;
    let tree = if otel_span {
        otel_readme_markdown_tree(cue.export("otelSpanPages")?)?
    } else if target == CUE_OTEL_SIGNALS_MARKDOWN {
        otel_mixed_markdown_tree(cue.export("otelMixedPages")?)?
    } else if target == CUE_OTEL_ATTRIBUTE_MARKDOWN {
        otel_readme_markdown_tree(cue.export("otelAttributePages")?)?
    } else if target == CUE_OTEL_METRIC_MARKDOWN {
        otel_signal_page_tree(cue.export("otelMetricPages")?, "metric", "metrics.md")?
    } else if target == CUE_OTEL_EVENT_MARKDOWN {
        otel_signal_page_tree(cue.export("otelEventPages")?, "event", "events.md")?
    } else if target == CUE_OTEL_ENTITY_MARKDOWN {
        otel_signal_page_tree(cue.export("otelEntityPages")?, "entity", "entities.md")?
    } else {
        let pages = if include_index {
            cue.export("registryMarkdown")?
        } else {
            MarkdownPages {
                metrics: cue.export("metricMarkdown")?,
                ..Default::default()
            }
        };
        compact_markdown_tree(pages, include_index)?
    };
    let write_error = |path: &Path, error: std::io::Error| Error::OutputWrite {
        path: path.to_path_buf(),
        error: error.to_string(),
    };
    if let Some(parent) = output.parent().filter(|p| !p.as_os_str().is_empty()) {
        fs::create_dir_all(parent).map_err(|e| write_error(parent, e))?;
    }
    fs::create_dir(output).map_err(|e| write_error(output, e))?;
    let write_page = |path: &Path, content: &str| {
        fs::File::create_new(path)
            .and_then(|mut file| file.write_all(content.as_bytes()))
            .map_err(|e| write_error(path, e))
    };
    for (subdir, pages) in tree.directories {
        let dir = output.join(subdir);
        fs::create_dir(&dir).map_err(|e| write_error(&dir, e))?;
        for (name, body) in pages {
            write_page(&dir.join(name), &body)?;
        }
    }
    if let Some((name, body)) = tree.index {
        write_page(&output.join(name), &body)?;
    }
    log_success(format!("Markdown generated in `{}`", output.display()));
    Ok(ExitDirectives {
        exit_code: 0,
        warnings,
    })
}

// Keep the effect limited to a fixed output file. CUE validates and renders the
// complete projection before the destination is touched.
#[expect(
    clippy::create_dir,
    reason = "reserve fresh output without overwriting"
)]
fn generate_cue_grouped_attributes(
    files: &[PathBuf],
    policy: Option<&Path>,
    output: &Path,
) -> Result<ExitDirectives, DiagnosticMessages> {
    let cue = CueRegistry::snapshot(
        files,
        policy,
        &[(
            "grouped_attributes.cue",
            include_str!("../../cue-native/grouped-attributes.cue"),
        )],
    )?;
    let warnings = cue.validate()?;
    let json = cue.export_raw("groupedAttributes", "json")?;
    let write_error = |path: &Path, error: std::io::Error| Error::OutputWrite {
        path: path.to_path_buf(),
        error: error.to_string(),
    };
    if let Some(parent) = output.parent().filter(|p| !p.as_os_str().is_empty()) {
        fs::create_dir_all(parent).map_err(|e| write_error(parent, e))?;
    }
    fs::create_dir(output).map_err(|e| write_error(output, e))?;
    let artifact = output.join("grouped-attributes.json");
    let mut file = fs::File::create_new(&artifact).map_err(|e| write_error(&artifact, e))?;
    file.write_all(&json)
        .map_err(|e| write_error(&artifact, e))?;
    log_success(format!(
        "Grouped attributes generated in `{}`",
        output.display()
    ));
    Ok(ExitDirectives {
        exit_code: 0,
        warnings,
    })
}

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct LocalGeneratorOutput {
    attributes_md: Option<String>,
    always_md: Option<String>,
    readme_md: Option<String>,
    out_md: Option<String>,
    mode_txt: Option<String>,
    version: Option<String>,
    files: Option<Vec<LocalGeneratedFile>>,
}

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct LocalGeneratedFile {
    path: String,
    contents: String,
}

#[derive(serde::Deserialize)]
struct LocalGeneratorEvaluation {
    #[serde(rename = "generatorOutput")]
    output: LocalGeneratorOutput,
}

#[derive(Clone, Copy)]
enum LocalGenerator {
    Attributes,
    ConditionalMarkdown,
    TextMarkdown,
    SchemaUrlText,
    FlatFiles,
    AttributeTree,
    MetricTree,
}

impl LocalGenerator {
    fn contract(self) -> &'static str {
        match self {
            Self::Attributes => {
                r#"package generator
generatorParameters: close({
    generate_public_attributes: *true | bool
})
generatorOutput: close({
    attributes_md?: string
    if !generatorParameters.generate_public_attributes { attributes_md?: _|_ }
})
"#
            }
            Self::ConditionalMarkdown => {
                r#"package generator
generatorParameters: close({
    gen_readme: *false | bool
})
generatorOutput: close({
    always_md!: string
    if generatorParameters.gen_readme { readme_md!: string }
    if !generatorParameters.gen_readme { readme_md?: _|_ }
})
"#
            }
            Self::TextMarkdown => include_str!("../../cue-native/local-text-markdown.cue"),
            Self::AttributeTree => include_str!("../../cue-native/local-attribute-tree.cue"),
            Self::MetricTree => include_str!("../../cue-native/local-metric-tree.cue"),
            Self::FlatFiles => include_str!("../../cue-native/local-flat-files.cue"),
            Self::SchemaUrlText => {
                r#"package generator
generatorParameters: close({})
generatorOutput: close({mode_txt!: string})
"#
            }
        }
    }

    fn target(self) -> &'static str {
        match self {
            Self::Attributes => CUE_LOCAL_ATTRIBUTES,
            Self::ConditionalMarkdown => CUE_LOCAL_CONDITIONAL_MARKDOWN,
            Self::TextMarkdown => CUE_LOCAL_TEXT_MARKDOWN,
            Self::SchemaUrlText => CUE_LOCAL_SCHEMA_URL_TEXT,
            Self::FlatFiles => CUE_LOCAL_FLAT_FILES,
            Self::AttributeTree => CUE_LOCAL_ATTRIBUTE_TREE,
            Self::MetricTree => CUE_LOCAL_METRIC_TREE,
        }
    }
}

#[derive(serde::Deserialize, serde::Serialize)]
struct GeneratorAttributeNamespace {
    root_namespace: String,
    attributes: Vec<GeneratorAttribute>,
}

#[derive(serde::Deserialize, serde::Serialize)]
struct GeneratorAttribute {
    key: String,
    brief: String,
}

#[derive(serde::Deserialize)]
struct GeneratorMetricNamespace {
    root_namespace: String,
}

struct LocalGeneratorSnapshot {
    input: String,
    warnings: Option<DiagnosticMessages>,
    namespaces: Vec<String>,
}

fn local_generator_snapshot(
    kind: LocalGenerator,
    files: &[PathBuf],
    policy: Option<&Path>,
    stable_only: Option<&Value>,
) -> Result<LocalGeneratorSnapshot, DiagnosticMessages> {
    if matches!(kind, LocalGenerator::MetricTree) {
        let stable_only = stable_only
            .map(|value| {
                value.as_bool().ok_or_else(|| {
                    cue_error("CUE metric generator requires a boolean stable_only parameter")
                })
            })
            .transpose()?
            .unwrap_or(false);
        let selection =
            format!("package registry\n_groupedMetricOptions: stable_only: {stable_only}\n");
        let cue = flat::snapshot_registry(
            files,
            policy,
            &[
                (
                    "grouped_metrics.cue",
                    include_str!("../../cue-native/grouped-metrics.cue"),
                ),
                ("metric_selection.cue", &selection),
            ],
        )?;
        let warnings = cue.validate()?;
        let rows: Value = cue.export("metricGeneratorInput")?;
        let groups: Vec<GeneratorMetricNamespace> =
            serde_json::from_value(rows["namespaces"].clone()).map_err(cue_error)?;
        let namespaces = groups.into_iter().map(|row| row.root_namespace).collect();
        // Keep the canonical projection intact; only the namespace keys are
        // decoded separately for the host's independent path authorization.
        let context = serde_json::to_string(&rows).map_err(cue_error)?;
        return Ok(LocalGeneratorSnapshot {
            input: context,
            warnings,
            namespaces,
        });
    }
    if matches!(kind, LocalGenerator::AttributeTree) {
        let cue = flat::snapshot_registry(
            files,
            policy,
            &[(
                "grouped_attributes.cue",
                include_str!("../../cue-native/grouped-attributes.cue"),
            )],
        )?;
        let warnings = cue.validate()?;
        let rows: Vec<GeneratorAttributeNamespace> = cue.export("groupedAttributes")?;
        let namespaces = rows.iter().map(|row| row.root_namespace.clone()).collect();
        let rows = serde_json::to_string(&rows).map_err(cue_error)?;
        return Ok(LocalGeneratorSnapshot {
            input: format!(
                "version: \"weaver.generator.attribute-namespaces/v1\"\nnamespaces: {rows}"
            ),
            warnings,
            namespaces,
        });
    }
    if matches!(
        kind,
        LocalGenerator::SchemaUrlText | LocalGenerator::FlatFiles
    ) {
        let cue = if matches!(kind, LocalGenerator::FlatFiles) {
            flat::snapshot_registry(files, policy, &[])?
        } else {
            CueRegistry::snapshot_offline(files, policy, &[])?
        };
        let warnings = cue.validate()?;
        let url: String = cue.export("resolvedRegistry.publication.schema_url")?;
        let value = serde_json::to_string(&url).map_err(cue_error)?;
        let version = if matches!(kind, LocalGenerator::FlatFiles) {
            "version: \"weaver.generator.context/v1\"\n"
        } else {
            ""
        };
        return Ok(LocalGeneratorSnapshot {
            input: format!("{version}schema_url: {value}"),
            warnings,
            namespaces: Vec::new(),
        });
    }
    let cue = CueRegistry::snapshot(
        files,
        policy,
        &[
            (
                "grouped_attributes.cue",
                include_str!("../../cue-native/grouped-attributes.cue"),
            ),
            (
                "generator_attribute_names.cue",
                "package registry
groupedAttributeOptions: ignore_code_generation_annotations: false
generatorAttributeNames: _groupedAttributeKeys
",
            ),
        ],
    )?;
    let warnings = cue.validate()?;
    let names: Vec<String> = cue.export("generatorAttributeNames")?;
    let names = serde_json::to_string(&names).map_err(cue_error)?;
    Ok(LocalGeneratorSnapshot {
        input: format!("attribute_names: [...string] & {names}"),
        warnings,
        namespaces: Vec::new(),
    })
}

#[expect(
    clippy::create_dir,
    reason = "reserve a new directory without clobbering"
)]
fn publish_single_text(
    output: &Path,
    filename: &str,
    text: &str,
) -> Result<(), DiagnosticMessages> {
    let write_error = |path: &Path, error: std::io::Error| Error::OutputWrite {
        path: path.to_path_buf(),
        error: error.to_string(),
    };
    let parent = output.parent().filter(|path| !path.as_os_str().is_empty());
    if let Some(parent) = parent {
        fs::create_dir_all(parent).map_err(|e| write_error(parent, e))?;
    }
    let mut staged = tempfile::NamedTempFile::new_in(parent.unwrap_or_else(|| Path::new(".")))
        .map_err(|e| write_error(output, e))?;
    staged
        .write_all(text.as_bytes())
        .map_err(|e| write_error(output, e))?;
    fs::create_dir(output).map_err(|e| write_error(output, e))?;
    let artifact = output.join(filename);
    if let Err(error) = staged.persist_noclobber(&artifact) {
        let _ = fs::remove_dir(output);
        return Err(write_error(&artifact, error.error).into());
    }
    log_success(format!("Generated {}", artifact.display()));
    Ok(())
}

fn publish_schema_url_text(output: &Path, text: &str) -> Result<(), DiagnosticMessages> {
    publish_single_text(output, "mode.txt", text)
}

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct FixedRustArtifactPlan {
    version: String,
    files: Vec<LocalGeneratedFile>,
}

fn generate_cue_local_rust_attribute_index(
    files: &[PathBuf],
    output: &Path,
) -> Result<ExitDirectives, DiagnosticMessages> {
    flat::require_supported_if(true)?;
    let cue = flat::snapshot_registry(
        files,
        None,
        &[(
            "rust_attribute_index.cue",
            include_str!("../../cue-native/rust-attribute-index.cue"),
        )],
    )?;
    let warnings = cue.validate()?;
    let plan: FixedRustArtifactPlan = cue.export("rustAttributeIndexPlan")?;
    flat::publish(
        output,
        Some(&plan.version),
        &plan.files,
        flat::OutputLayout::RustAttributeIndex,
    )?;
    Ok(ExitDirectives {
        exit_code: 0,
        warnings,
    })
}

fn generate_cue_local_rust_metric_index(
    files: &[PathBuf],
    output: &Path,
) -> Result<ExitDirectives, DiagnosticMessages> {
    flat::require_supported_if(true)?;
    let cue = flat::snapshot_registry(
        files,
        None,
        &[(
            "rust_metric_index.cue",
            include_str!("../../cue-native/rust-metric-index.cue"),
        )],
    )?;
    let warnings = cue.validate()?;
    let plan: FixedRustArtifactPlan = cue.export("rustMetricIndexPlan")?;
    flat::publish(
        output,
        Some(&plan.version),
        &plan.files,
        flat::OutputLayout::RustMetricIndex,
    )?;
    Ok(ExitDirectives {
        exit_code: 0,
        warnings,
    })
}

fn generate_cue_local_rust_attribute_namespace(
    files: &[PathBuf],
    output: &Path,
    namespace: flat::RustAttributeNamespace,
) -> Result<ExitDirectives, DiagnosticMessages> {
    flat::require_supported_if(true)?;
    let cue = flat::snapshot_registry(
        files,
        None,
        &[
            ("rust_attribute_namespace.cue", namespace.projection()),
            ("rust_attribute_selection.cue", namespace.selection()),
        ],
    )?;
    let warnings = cue.validate()?;
    let plan: FixedRustArtifactPlan = cue.export("rustAttributeNamespacePlan")?;
    flat::publish(
        output,
        Some(&plan.version),
        &plan.files,
        flat::OutputLayout::RustAttributeNamespace(namespace),
    )?;
    Ok(ExitDirectives {
        exit_code: 0,
        warnings,
    })
}

fn generate_cue_local_entity_identity(
    files: &[PathBuf],
    output: &Path,
) -> Result<ExitDirectives, DiagnosticMessages> {
    let cue = CueRegistry::snapshot_offline(
        files,
        None,
        &[(
            "local_entity_identity.cue",
            include_str!("../../cue-native/local-entity-identity.cue"),
        )],
    )?;
    let warnings = cue.validate()?;
    let text: String = cue.export("localEntityIdentity.text")?;
    publish_single_text(output, "entity_identity.txt", &text)?;
    Ok(ExitDirectives {
        exit_code: 0,
        warnings,
    })
}

mod flat;
/// Run a standalone, caller-supplied CUE projection against a validated
/// registry. The package cannot add constraints to the registry. Each target
/// grants only its named output capabilities.
#[expect(
    clippy::create_dir,
    reason = "reserve fresh output without overwriting"
)]
fn generate_cue_local(
    kind: LocalGenerator,
    files: &[PathBuf],
    policy: Option<&Path>,
    output: &Path,
    templates: &str,
    parameters: Option<&[(String, Value)]>,
) -> Result<ExitDirectives, DiagnosticMessages> {
    let VirtualDirectoryPath::LocalFolder { path } = templates
        .parse::<VirtualDirectoryPath>()
        .map_err(cue_error)?
    else {
        return Err(cue_error(format!(
            "{} requires a local directory with generator.cue",
            kind.target(),
        )));
    };
    let templates = Path::new(&path);
    let schema_url_mode = matches!(kind, LocalGenerator::SchemaUrlText);
    let file_plan = matches!(
        kind,
        LocalGenerator::FlatFiles | LocalGenerator::AttributeTree | LocalGenerator::MetricTree
    );
    flat::require_supported_if(file_plan)?;
    let generator = if file_plan {
        flat::read_generator(templates)?
    } else {
        if schema_url_mode && !fs::symlink_metadata(templates).map_err(cue_error)?.is_dir() {
            return Err(cue_error(
                "schema URL generator requires a real template directory",
            ));
        }
        let generator = templates.join("generator.cue");
        let malformed_package =
            |e: std::io::Error| cue_error(format!("could not read {}: {e}", generator.display()));
        let generator_metadata = if schema_url_mode {
            fs::symlink_metadata(&generator)
        } else {
            fs::metadata(&generator)
        };
        if !generator_metadata.map_err(malformed_package)?.is_file() {
            return Err(cue_error(format!(
                "expected a regular CUE file: {}",
                generator.display()
            )));
        }
        fs::read_to_string(&generator).map_err(malformed_package)?
    };

    let mut params = BTreeMap::new();
    for (key, value) in parameters.into_iter().flatten() {
        if params.insert(key.as_str(), value).is_some() {
            return Err(cue_error(format!(
                "duplicate CUE generator parameter {key}"
            )));
        }
    }
    let selected = params
        .get("include_namespace")
        .and_then(|value| value.as_str())
        .filter(|name| !name.is_empty());
    let LocalGeneratorSnapshot {
        input,
        warnings,
        namespaces,
    } = local_generator_snapshot(kind, files, policy, params.get("stable_only").copied())?;
    let params = serde_json::to_string(&params).map_err(cue_error)?;
    let input = if matches!(kind, LocalGenerator::MetricTree) {
        input
    } else {
        format!("{{\n    {input}\n}}")
    };
    let staging = tempfile::tempdir().map_err(cue_error)?;
    let package = staging.path().join("generator.cue");
    fs::write(&package, generator).map_err(cue_error)?;
    let contract = staging.path().join("contract.cue");
    fs::write(&contract, kind.contract()).map_err(cue_error)?;
    let arguments = staging.path().join("inputs.cue");
    fs::write(
        &arguments,
        format!(
            r#"package generator
generatorInput: close({input})
generatorParameters: {params}
"#,
        ),
    )
    .map_err(cue_error)?;
    let rendered = Command::new("cue")
        .current_dir(staging.path())
        .env("CUE_REGISTRY", "none")
        .env("CUE_CACHE_DIR", staging.path().join("cue-cache"))
        .args(["export", "--out", "json"])
        .args([package, arguments, contract])
        .output()
        .map_err(|e| cue_error(format!("could not run cue on PATH: {e}")))?;
    if !rendered.status.success() {
        return Err(cue_error(format!(
            "CUE generator failed ({}): {}",
            rendered.status,
            String::from_utf8_lossy(&rendered.stderr).trim()
        )));
    }
    // Export the complete package to validate the parameter and input seam
    // even when the package does not refer to them in its output expression.
    let LocalGeneratorEvaluation { output: rendered } =
        serde_json::from_slice(&rendered.stdout).map_err(cue_error)?;
    if file_plan {
        if rendered.attributes_md.is_some()
            || rendered.always_md.is_some()
            || rendered.readme_md.is_some()
            || rendered.out_md.is_some()
            || rendered.mode_txt.is_some()
        {
            return Err(cue_error(
                "unexpected single-file output in a generated file plan",
            ));
        }
        let files = rendered
            .files
            .as_deref()
            .ok_or_else(|| cue_error("flat generator returned no file plan"))?;
        let publication = match kind {
            LocalGenerator::AttributeTree => flat::OutputLayout::AttributeTree {
                namespaces: &namespaces,
                selected,
            },
            LocalGenerator::MetricTree => flat::OutputLayout::MetricTree {
                namespaces: &namespaces,
            },
            _ => flat::OutputLayout::Flat,
        };
        flat::publish(output, rendered.version.as_deref(), files, publication)?;
        return Ok(ExitDirectives {
            exit_code: 0,
            warnings,
        });
    }
    if schema_url_mode {
        let text = rendered
            .mode_txt
            .as_deref()
            .ok_or_else(|| cue_error("schema URL generator returned no mode_txt"))?;
        publish_schema_url_text(output, text)?;
        return Ok(ExitDirectives {
            exit_code: 0,
            warnings,
        });
    }
    let artifacts = [
        ("attributes.md", rendered.attributes_md),
        ("always.md", rendered.always_md),
        ("readme.md", rendered.readme_md),
        ("out.md", rendered.out_md),
    ];
    if artifacts.iter().any(|(_, content)| content.is_some()) {
        let write_error = |path: &Path, error: std::io::Error| Error::OutputWrite {
            path: path.to_path_buf(),
            error: error.to_string(),
        };
        if let Some(parent) = output.parent().filter(|p| !p.as_os_str().is_empty()) {
            fs::create_dir_all(parent).map_err(|e| write_error(parent, e))?;
        }
        fs::create_dir(output).map_err(|e| write_error(output, e))?;
        for (name, content) in artifacts {
            if let Some(content) = content {
                let artifact = output.join(name);
                fs::File::create_new(&artifact)
                    .and_then(|mut file| file.write_all(content.as_bytes()))
                    .map_err(|e| write_error(&artifact, e))?;
                log_success(format!("Generated {}", artifact.display()));
            }
        }
    }
    Ok(ExitDirectives {
        exit_code: 0,
        warnings,
    })
}

/// Generate artifacts from a semantic convention registry.
pub(crate) fn command(
    args: &RegistryGenerateArgs,
    cfg: Option<&ProjectWeaverConfig>,
    vdir_loader: &VirtualDirectoryLoader,
) -> Result<ExitDirectives, DiagnosticMessages> {
    let cmd_config = load_config(args, cfg)?;
    let config = &cmd_config.config;
    if matches!(
        config.target.as_str(),
        CUE_LOCAL_RUST_ATTRIBUTE_INDEX
            | CUE_LOCAL_RUST_ATTRIBUTE_NAMESPACE
            | CUE_LOCAL_RUST_METRIC_INDEX
    ) {
        let namespace_target = config.target == CUE_LOCAL_RUST_ATTRIBUTE_NAMESPACE;
        // A fixed artifact, never the Forge Rust target or its fallback.
        let (Some(files), Some(output)) = (&args.cue_file, &args.output) else {
            return Err(cue_error(format!(
                "{} requires explicit --cue-file and an output directory",
                config.target
            )));
        };
        if args.target.as_deref() != Some(config.target.as_str())
            || args.registry.v2 != Some(true)
            || args.policy.skip_policies != Some(true)
            || cfg.is_some()
            || args.templates.is_some()
            || args.template_config.is_some()
            || (!namespace_target && args.param.is_some())
            || args.params.is_some()
            || args.future
            || weaver_common::diagnostic::is_future_mode_enabled()
            || args.registry.follow_symlinks.is_some()
            || args.registry.include_unreferenced.is_some()
            || args.policy.policies.is_some()
            || args.policy.policy_timeout.is_some()
            || args.policy.display_policy_coverage.is_some()
            || args.cue_policy_file.is_some()
            || args.diagnostic.diagnostic_template.is_some()
            || args.diagnostic.diagnostic_stdout == Some(true)
        {
            return Err(cue_error(format!(
                "{} requires explicit --v2 and --skip-policies; it does not accept project config, templates, legacy parameters, policies, or resolution overrides",
                config.target
            )));
        }
        guard_cue_registry(
            files,
            None,
            cmd_config.registry.v2,
            &cmd_config.policy,
            &args.registry,
            &args.policy,
            cfg,
        )?;
        if namespace_target {
            let namespace = match args.param.as_deref() {
                Some([(name, value)]) if name == "namespace" => match value.as_str() {
                    Some("client") => flat::RustAttributeNamespace::Client,
                    Some("server") => flat::RustAttributeNamespace::Server,
                    Some("error") => flat::RustAttributeNamespace::Error,
                    _ => return Err(cue_error("namespace must be client, server, or error")),
                },
                _ => {
                    return Err(cue_error(
                        "cue-local-rust-attribute-namespace requires exactly one --param namespace=client|server|error",
                    ));
                }
            };
            return generate_cue_local_rust_attribute_namespace(files, output, namespace);
        }
        if config.target == CUE_LOCAL_RUST_METRIC_INDEX {
            return generate_cue_local_rust_metric_index(files, output);
        }
        return generate_cue_local_rust_attribute_index(files, output);
    }
    if config.target == CUE_LOCAL_ENTITY_IDENTITY {
        // This stock-shaped report is deliberately an explicit local lane,
        // never a fallback or a replacement for a matching Forge target.
        let (Some(files), Some(output)) = (&args.cue_file, &args.output) else {
            return Err(cue_error(
                "cue-local-entity-identity requires explicit --cue-file and an output directory",
            ));
        };
        if args.target.as_deref() != Some(CUE_LOCAL_ENTITY_IDENTITY)
            || args.registry.v2 != Some(true)
            || args.policy.skip_policies != Some(true)
            || cfg.is_some()
            || args.templates.is_some()
            || args.template_config.is_some()
            || args.param.is_some()
            || args.params.is_some()
            || args.future
            || weaver_common::diagnostic::is_future_mode_enabled()
            || args.registry.follow_symlinks.is_some()
            || args.registry.include_unreferenced.is_some()
            || args.policy.policies.is_some()
            || args.policy.policy_timeout.is_some()
            || args.policy.display_policy_coverage.is_some()
            || args.cue_policy_file.is_some()
            || args.diagnostic.diagnostic_template.is_some()
            || args.diagnostic.diagnostic_stdout == Some(true)
        {
            return Err(cue_error(
                "cue-local-entity-identity requires explicit --v2 and --skip-policies; it does not accept project config, templates, parameters, policies, or resolution overrides",
            ));
        }
        guard_cue_registry(
            files,
            None,
            cmd_config.registry.v2,
            &cmd_config.policy,
            &args.registry,
            &args.policy,
            cfg,
        )?;
        return generate_cue_local_entity_identity(files, output);
    }
    let local_generator = match config.target.as_str() {
        CUE_LOCAL_ATTRIBUTES => Some(LocalGenerator::Attributes),
        CUE_LOCAL_CONDITIONAL_MARKDOWN => Some(LocalGenerator::ConditionalMarkdown),
        CUE_LOCAL_TEXT_MARKDOWN => Some(LocalGenerator::TextMarkdown),
        CUE_LOCAL_SCHEMA_URL_TEXT => Some(LocalGenerator::SchemaUrlText),
        CUE_LOCAL_FLAT_FILES => Some(LocalGenerator::FlatFiles),
        CUE_LOCAL_ATTRIBUTE_TREE => Some(LocalGenerator::AttributeTree),
        CUE_LOCAL_METRIC_TREE => Some(LocalGenerator::MetricTree),
        _ => None,
    };
    if local_generator.is_some()
        || matches!(
            config.target.as_str(),
            "cue-metric-markdown"
                | "cue-registry-markdown"
                | CUE_OTEL_SPAN_MARKDOWN
                | CUE_OTEL_EVENT_MARKDOWN
                | CUE_OTEL_ENTITY_MARKDOWN
                | CUE_OTEL_ATTRIBUTE_MARKDOWN
                | CUE_OTEL_METRIC_MARKDOWN
                | CUE_OTEL_SIGNALS_MARKDOWN
                | CUE_GROUPED_ATTRIBUTES
        )
    {
        if (local_generator.is_none()
            && (config.templates != "templates"
                || args.templates.is_some()
                || args.param.is_some()))
            || args.template_config.is_some()
            || args.params.is_some()
            || args.future
            || cfg.is_some_and(|c| c.template != Default::default())
        {
            let message = if local_generator.is_some() {
                "CUE local generators do not accept legacy template settings, parameter files, or --future"
            } else {
                "CUE Markdown targets do not accept Jinja templates, parameters, or --future"
            };
            return Err(cue_error(message));
        }
        let cue_policy = config.cue_policy_file.as_deref();
        let Some(files) = &config.cue_file else {
            let explicit_entity_directory = args.target.as_deref()
                == Some(CUE_OTEL_ENTITY_MARKDOWN)
                && args.registry.registry.is_some();
            if config.target != CUE_OTEL_SIGNALS_MARKDOWN && !explicit_entity_directory {
                return Err(cue_error(format!("{} requires --cue-file", config.target)));
            }
            if cue_policy.is_some()
                || !cmd_config.policy.skip_policies
                || args.policy.policies.is_some()
                || args.policy.policy_timeout.is_some()
                || args.policy.display_policy_coverage.is_some()
                || cfg.is_some_and(|c| {
                    c.policy.paths.is_some()
                        || c.policy.timeout.is_some()
                        || c.policy.display_policy_coverage.is_some()
                        || c.policy.finding_filters.is_some()
                })
            {
                return Err(cue_error(
                    "local CUE Markdown generation requires --skip-policies and does not accept other policy settings",
                ));
            }
            let source = MarkdownSource::local_v2(
                &args.registry,
                &cmd_config.registry,
                &cmd_config.resolve,
                cfg,
            )?;
            return generate_cue_markdown(source, &config.output, &config.target);
        };
        guard_cue_registry(
            files,
            cue_policy,
            cmd_config.registry.v2,
            &cmd_config.policy,
            &args.registry,
            &args.policy,
            cfg,
        )?;
        if let Some(kind) = local_generator {
            return generate_cue_local(
                kind,
                files,
                cue_policy,
                &config.output,
                &config.templates,
                args.param.as_deref(),
            );
        }
        if config.target == CUE_GROUPED_ATTRIBUTES {
            return generate_cue_grouped_attributes(files, cue_policy, &config.output);
        }
        return generate_cue_markdown(
            MarkdownSource::CueFiles(files, cue_policy),
            &config.output,
            &config.target,
        );
    }
    if config.cue_file.is_some() || config.cue_policy_file.is_some() {
        return Err(cue_error(
            "CUE inputs require cue-metric-markdown, cue-registry-markdown, cue-otel-span-markdown, cue-otel-event-markdown, cue-otel-entity-markdown, cue-otel-attribute-markdown, cue-otel-metric-markdown, cue-otel-signals-markdown, cue-grouped-attributes, cue-local-attributes, cue-local-conditional-markdown, cue-local-text-markdown, cue-local-schema-url-text, cue-local-flat-files, cue-local-attribute-tree, cue-local-metric-tree, cue-local-entity-identity, cue-local-rust-attribute-index, cue-local-rust-attribute-namespace, or cue-local-rust-metric-index",
        ));
    }
    if !cfg!(feature = "legacy-jinja") {
        return Err(Error::Config {
            error: "Jinja templates are unavailable in this build; select a supported CUE generation target".to_owned(),
        }
        .into());
    }
    info!(
        "Generating artifacts for the registry `{}`",
        cmd_config.registry.registry
    );

    let mut diag_msgs = DiagnosticMessages::empty();
    let weaver = WeaverEngine::new(
        &cmd_config.registry,
        &cmd_config.policy,
        &cmd_config.resolve,
        vdir_loader,
    );
    let config = cmd_config.config;
    let resolved = weaver.load_and_resolve_main(&mut diag_msgs)?;
    let params = generate_params(args)?;
    let templates: VirtualDirectoryPath = config
        .templates
        .parse::<VirtualDirectoryPath>()
        .map_err(|e| {
            DiagnosticMessages::from(Error::InvalidParams {
                params_file: PathBuf::from(&config.templates),
                error: e.to_string(),
            })
        })?;
    let target = config.target;
    let output_path = config.output;
    let templates_dir = vdir_loader
        .open(&templates)
        .map_err(|e| Error::InvalidParams {
            params_file: PathBuf::from(templates.to_string()),
            error: e.to_string(),
        })?;
    let loader = FileSystemFileLoader::try_new(resolve_templates_root(&templates_dir), &target)?;
    let mut config = if let Some(paths) = &args.template_config {
        WeaverConfig::try_from_config_files(paths)
    } else {
        WeaverConfig::try_from_path(loader.root())
    }?;
    crate::registry::apply_template_config(&mut config, cfg);
    let mut output = OutputProcessor::from_template_config(
        config,
        loader,
        params,
        OutputTarget::Directory(output_path),
    )?;
    resolved.check_after_resolution_policy(&mut diag_msgs)?;
    match resolved {
        // A v2 registry goes through `generate_v2_registry`, so a template can
        // look up the entities that `entity_associations` names.
        crate::weaver::Resolved::V2(v) => {
            output.generate_v2_registry(v.into_template_schema())?;
        }
        crate::weaver::Resolved::V1(v) => {
            output.generate(v.template_schema())?;
        }
    }

    if !diag_msgs.is_empty() {
        return Err(diag_msgs);
    }

    log_success("Artifacts generated successfully");
    Ok(ExitDirectives {
        exit_code: 0,
        warnings: None,
    })
}

/// Compute the effective templates root.
/// If a `registry` subdirectory exists under the provided templates directory,
/// that subdirectory is returned, otherwise the original directory path is returned.
pub(crate) fn resolve_templates_root(templates_dir: &VirtualDirectory) -> PathBuf {
    let base = templates_dir.path();
    let candidate = base.join("registry");
    if candidate.is_dir() {
        candidate
    } else {
        base.to_path_buf()
    }
}

/// Generate the parameters to pass to the templates.
/// The `--params` argument (if provided) is used to load the parameters from a YAML file.
/// Then the key-value pairs from the `--param` arguments are added to the parameters.
/// So `--param key=value` will override the value of `key` if it exists in the YAML file.
fn generate_params(args: &RegistryGenerateArgs) -> Result<Params, Error> {
    generate_params_shared(&args.param, &args.params)
}

pub(crate) fn generate_params_shared(
    direct: &Option<Vec<(String, Value)>>,
    file: &Option<PathBuf>,
) -> Result<Params, Error> {
    // Load the parameters from the YAML file or if not provided, use the default parameters.
    let mut params = if let Some(params_file) = file {
        let file = fs::File::open(params_file).map_err(|e| Error::InvalidParams {
            params_file: params_file.clone(),
            error: e.to_string(),
        })?;
        serde_saphyr::from_reader(file).map_err(|e| Error::InvalidParams {
            params_file: params_file.clone(),
            error: e.to_string(),
        })?
    } else {
        Params::default()
    };

    // Override the parameters with the key-value pairs from the command line.
    if let Some(param) = direct {
        for (name, value) in param {
            _ = params.params.insert(name.clone(), value.clone());
        }
    }
    Ok(params)
}

#[cfg(test)]
mod tests {
    #[cfg(all(feature = "legacy-jinja", feature = "legacy-jq"))]
    use std::path::{Path, PathBuf};

    #[cfg(all(feature = "legacy-jinja", feature = "legacy-jq"))]
    use tempfile::TempDir;
    #[cfg(all(feature = "legacy-jinja", feature = "legacy-jq"))]
    use weaver_diff::diff_dir;

    #[cfg(all(feature = "legacy-jinja", feature = "legacy-jq"))]
    use crate::cli::{Cli, Commands};
    use crate::registry::generate::RegistryGenerateArgs;
    #[cfg(all(feature = "legacy-jinja", feature = "legacy-jq"))]
    use crate::registry::{PolicyArgs, RegistryArgs, RegistryCommand, RegistrySubCommand};
    #[cfg(all(feature = "legacy-jinja", feature = "legacy-jq"))]
    use crate::run_command;
    #[cfg(all(feature = "legacy-jinja", feature = "legacy-jq"))]
    use weaver_common::vdir::VirtualDirectoryPath;

    #[test]
    fn schema_url_text_publication_never_replaces_a_competing_result() {
        let sandbox = tempfile::tempdir().expect("create sandbox");
        let output = sandbox.path().join("output");
        let gate = std::sync::Barrier::new(2);
        let results = std::thread::scope(|scope| {
            ["first complete result", "second complete result"]
                .map(|text| {
                    let gate = &gate;
                    let output = &output;
                    scope.spawn(move || {
                        let _ = gate.wait();
                        super::publish_schema_url_text(output, text)
                    })
                })
                .map(|thread| thread.join().expect("publication thread"))
        });
        let expected = match results {
            [Ok(()), Err(_)] => b"first complete result".as_slice(),
            [Err(_), Ok(())] => b"second complete result".as_slice(),
            other => panic!("expected exactly one successful publication: {other:?}"),
        };
        let artifact = output.join("mode.txt");
        assert_eq!(std::fs::read(&artifact).expect("published bytes"), expected);
        assert_eq!(
            std::fs::read_dir(&output)
                .expect("output directory")
                .count(),
            1
        );
        assert_eq!(
            std::fs::read_dir(sandbox.path()).expect("sandbox").count(),
            1
        );
        assert!(super::publish_schema_url_text(&output, "must not replace").is_err());
        assert_eq!(std::fs::read(&artifact).expect("retained bytes"), expected);
    }

    #[test]
    fn test_config_cli_consistency() {
        use crate::registry::tests::assert_config_cli_consistency;
        assert_config_cli_consistency::<RegistryGenerateArgs>();
    }

    #[cfg(all(feature = "legacy-jinja", feature = "legacy-jq"))]
    #[test]
    fn test_registry_generate() {
        let temp_output = tempfile::Builder::new()
            .prefix("output")
            .tempdir()
            .expect("Failed to create temporary directory")
            .keep();
        let cli = Cli {
            debug: 0,
            quiet: false,
            future: false,
            allow_git_credentials: false,
            config: None,
            vdir_max_size: None,
            vdir_max_archive_files: None,
            command: Some(Commands::Registry(RegistryCommand {
                command: RegistrySubCommand::Generate(RegistryGenerateArgs {
                    target: Some("rust".to_owned()),
                    output: Some(temp_output.clone()),
                    templates: Some("crates/weaver_codegen_test/templates/".to_owned()),
                    template_config: None,
                    param: None,
                    params: None,
                    cue_file: None,
                    cue_policy_file: None,
                    registry: RegistryArgs {
                        registry: Some(VirtualDirectoryPath::LocalFolder {
                            path: "crates/weaver_codegen_test/semconv_registry/".to_owned(),
                        }),
                        ..Default::default()
                    },
                    policy: PolicyArgs {
                        skip_policies: Some(true),
                        ..Default::default()
                    },
                    future: false,
                    diagnostic: Default::default(),
                }),
            })),
        };

        let exit_directive = run_command(&cli);
        // The command should succeed.
        assert_eq!(exit_directive.exit_code, 0);

        // Hashset containing recursively all the relative paths of rust files in the
        // output directory.
        let rust_files: std::collections::HashSet<_> = walkdir::WalkDir::new(&temp_output)
            .into_iter()
            .filter_map(|e| e.ok())
            .filter(|e| e.path().extension().is_some_and(|ext| ext == "rs"))
            .map(|e| {
                e.path()
                    .strip_prefix(&temp_output)
                    .unwrap()
                    .to_string_lossy()
                    .to_string()
            })
            .collect();

        let expected_rust_files = vec![
            "attributes/client.rs",
            "metrics/system.rs",
            "attributes/mod.rs",
            "metrics/http.rs",
            "attributes/exception.rs",
            "attributes/server.rs",
            "metrics/mod.rs",
            "attributes/network.rs",
            "attributes/url.rs",
            "attributes/http.rs",
            "attributes/system.rs",
            "attributes/error.rs",
        ]
        .into_iter()
        .map(|s| {
            // Split the string by `/` and join the parts with the OS specific separator.
            s.split('/')
                .collect::<PathBuf>()
                .to_string_lossy()
                .to_string()
        })
        .collect::<std::collections::HashSet<_>>();

        assert_eq!(rust_files, expected_rust_files);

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
                command: RegistrySubCommand::Generate(RegistryGenerateArgs {
                    target: Some("rust".to_owned()),
                    output: Some(temp_output.clone()),
                    templates: Some("crates/weaver_codegen_test/templates/".to_owned()),
                    template_config: None,
                    param: None,
                    params: None,
                    cue_file: None,
                    cue_policy_file: None,
                    registry: RegistryArgs {
                        registry: Some(VirtualDirectoryPath::LocalFolder {
                            path: "crates/weaver_codegen_test/semconv_registry/".to_owned(),
                        }),
                        ..Default::default()
                    },
                    policy: PolicyArgs {
                        ..Default::default()
                    },
                    future: false,
                    diagnostic: Default::default(),
                }),
            })),
        };

        let exit_directive = run_command(&cli);
        // The command should exit with an error code.
        assert_eq!(exit_directive.exit_code, 1);
    }

    #[cfg(all(feature = "legacy-jinja", feature = "legacy-jq"))]
    #[test]
    fn test_registry_generate_with_config() {
        let temp_output = TempDir::new()
            .expect("Failed to create temporary directory")
            .keep();
        let cli = Cli {
            debug: 0,
            quiet: false,
            future: false,
            allow_git_credentials: false,
            config: None,
            vdir_max_size: None,
            vdir_max_archive_files: None,
            command: Some(Commands::Registry(RegistryCommand {
                command: RegistrySubCommand::Generate(RegistryGenerateArgs {
                    target: Some("rust".to_owned()),
                    output: Some(temp_output.clone()),
                    templates: Some("crates/weaver_codegen_test/templates/".to_owned()),
                    template_config: Some(vec![
                        PathBuf::from(
                            "crates/weaver_codegen_test/templates/registry/alt_weaver.yaml",
                        ),
                        PathBuf::from(
                            "crates/weaver_codegen_test/templates/registry/rust/weaver.yaml",
                        ),
                    ]),
                    param: None,
                    params: None,
                    cue_file: None,
                    cue_policy_file: None,
                    registry: RegistryArgs {
                        registry: Some(VirtualDirectoryPath::LocalFolder {
                            path: "crates/weaver_codegen_test/semconv_registry/".to_owned(),
                        }),
                        ..Default::default()
                    },
                    policy: PolicyArgs {
                        skip_policies: Some(true),
                        ..Default::default()
                    },
                    future: false,
                    diagnostic: Default::default(),
                }),
            })),
        };

        let exit_directive = run_command(&cli);
        // The command should succeed.
        assert_eq!(exit_directive.exit_code, 0);

        // Hashset containing recursively all the relative paths of rust files in the
        // output directory.
        let rust_files: std::collections::HashSet<_> = walkdir::WalkDir::new(&temp_output)
            .into_iter()
            .filter_map(|e| e.ok())
            .filter(|e| e.path().extension().is_some_and(|ext| ext == "rs"))
            .map(|e| {
                e.path()
                    .strip_prefix(&temp_output)
                    .unwrap()
                    .to_string_lossy()
                    .to_string()
            })
            .collect();

        let expected_rust_files = vec![
            "attributes/client.rs",
            "attributes/mod.rs",
            "attributes/exception.rs",
            "attributes/server.rs",
            "attributes/network.rs",
            "attributes/url.rs",
            "attributes/http.rs",
            "attributes/system.rs",
            "attributes/error.rs",
        ]
        .into_iter()
        .map(|s| {
            // Split the string by `/` and join the parts with the OS specific separator.
            s.split('/')
                .collect::<PathBuf>()
                .to_string_lossy()
                .to_string()
        })
        .collect::<std::collections::HashSet<_>>();

        assert_eq!(rust_files, expected_rust_files);
    }

    #[cfg(all(feature = "legacy-jinja", feature = "legacy-jq"))]
    #[test]
    fn test_registry_generate_with_symbolic_link_cases() {
        env_logger::builder().is_test(true).init();
        let test_cases = vec![
            (
                true, // follow_symlinks
                vec![
                    // expected files when following symlinks
                    "attributes/client.rs",
                    "metrics/system.rs",
                    "attributes/mod.rs",
                    "metrics/http.rs",
                    "attributes/exception.rs",
                    "attributes/server.rs",
                    "metrics/mod.rs",
                    "attributes/network.rs",
                    "attributes/url.rs",
                    "attributes/http.rs",
                    "attributes/system.rs",
                    "attributes/error.rs",
                ],
            ),
            (
                false,  // don't follow_symlinks
                vec![], // expect no files when not following symlinks
            ),
        ];

        for (follow_symlinks, expected_files) in test_cases {
            let temp_output = TempDir::new()
                .expect("Failed to create temporary directory")
                .keep();

            let cli = Cli {
                debug: 1,
                quiet: false,
                future: false,
                allow_git_credentials: false,
                config: None,
                vdir_max_size: None,
                vdir_max_archive_files: None,
                command: Some(Commands::Registry(RegistryCommand {
                    command: RegistrySubCommand::Generate(RegistryGenerateArgs {
                        target: Some("rust".to_owned()),
                        output: Some(temp_output.clone()),
                        templates: Some("crates/weaver_codegen_test/templates/".to_owned()),
                        template_config: None,
                        param: None,
                        params: None,
                        cue_file: None,
                        cue_policy_file: None,
                        registry: RegistryArgs {
                            registry: Some(VirtualDirectoryPath::LocalFolder {
                                path: "data/symbolic_test/".to_owned(),
                            }),
                            follow_symlinks: Some(follow_symlinks),
                            ..Default::default()
                        },
                        policy: PolicyArgs {
                            skip_policies: Some(true),
                            ..Default::default()
                        },
                        future: false,
                        diagnostic: Default::default(),
                    }),
                })),
            };

            let exit_directive = run_command(&cli);
            // The command should succeed in both cases
            assert_eq!(exit_directive.exit_code, 0);

            // Get the actual generated files
            let rust_files: std::collections::HashSet<_> = walkdir::WalkDir::new(&temp_output)
                .into_iter()
                .filter_map(|e| e.ok())
                .filter(|e| e.path().extension().is_some_and(|ext| ext == "rs"))
                .map(|e| {
                    e.path()
                        .strip_prefix(&temp_output)
                        .unwrap()
                        .to_string_lossy()
                        .to_string()
                })
                .collect();

            // Convert expected files to paths with proper OS separators
            let expected_rust_files: std::collections::HashSet<_> = expected_files
                .into_iter()
                .map(|s| {
                    s.split('/')
                        .collect::<PathBuf>()
                        .to_string_lossy()
                        .to_string()
                })
                .collect();

            assert_eq!(
                rust_files, expected_rust_files,
                "File sets don't match for follow_symlinks = {follow_symlinks}"
            );
        }
    }

    #[cfg(all(feature = "legacy-jinja", feature = "legacy-jq"))]
    #[test]
    fn test_registry_generate_v2() {
        let temp_output = Path::new("tests/v2_forge/observed_output");

        // Delete all the files in the observed_output/target directory
        // before generating the new files.
        std::fs::remove_dir_all(temp_output).unwrap_or_default();

        let cli = Cli {
            debug: 0,
            quiet: false,
            future: false,
            allow_git_credentials: false,
            config: None,
            vdir_max_size: None,
            vdir_max_archive_files: None,
            command: Some(Commands::Registry(RegistryCommand {
                command: RegistrySubCommand::Generate(RegistryGenerateArgs {
                    target: Some("markdown".to_owned()),
                    output: Some(temp_output.to_path_buf()),
                    templates: Some("tests/v2_forge/templates/".to_owned()),
                    template_config: None,
                    param: None,
                    params: None,
                    cue_file: None,
                    cue_policy_file: None,
                    registry: RegistryArgs {
                        registry: Some(VirtualDirectoryPath::LocalFolder {
                            path: "tests/v2_forge/model/".to_owned(),
                        }),
                        v2: Some(true),
                        ..Default::default()
                    },
                    policy: PolicyArgs {
                        skip_policies: Some(true),
                        ..Default::default()
                    },
                    future: false,
                    diagnostic: Default::default(),
                }),
            })),
        };

        let exit_directive = run_command(&cli);
        // The command should succeed.
        assert_eq!(exit_directive.exit_code, 0);

        // validate expected = observed.
        let expected_output = Path::new("tests/v2_forge/expected_output");
        assert!(diff_dir(expected_output, temp_output).unwrap());
    }
}
