// SPDX-License-Identifier: Apache-2.0

//! Perform checks on sample telemetry by:
//! - Comparing it to a semantic convention registry.
//! - Running built-in and custom policies to provide advice on how to improve the telemetry.

use std::cell::RefCell;
use std::collections::BTreeMap;
use std::fs;
use std::io::Read;
use std::net::{IpAddr, SocketAddr};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::rc::Rc;
use std::sync::Arc;

use axum::http::Uri;

use clap::Args;
#[cfg(feature = "legacy-jinja")]
use include_dir::{include_dir, Dir};
use serde::Deserialize;
use serde_json::{json, Value};

use log::info;
use weaver_checker::PolicyFinding;
use weaver_common::diagnostic::{DiagnosticMessage, DiagnosticMessages};
use weaver_common::vdir::{VirtualDirectoryLoader, VirtualDirectoryPath};
use weaver_common::{log_info, log_success, log_warn};
use weaver_config::live_check::{LiveCheckConfig, LiveCheckOtlpConfig, MatcherSampleType};
use weaver_config::{CommandConfig, FailOnLevel, WeaverConfig};
use weaver_emit::DEFAULT_OTLP_ENDPOINT;
use weaver_forge::v2::attribute::Attribute;
use weaver_forge::v2::metric::{Metric, MetricAttribute, MetricRefinement};
use weaver_forge::v2::registry::{ForgeResolvedRegistry, Refinements, Registry};
use weaver_forge::v2::span::{Span, SpanAttribute, SpanRefinement};
use weaver_forge::{OutputProcessor, OutputTarget};
use weaver_live_check::advice::{
    Advisor, DeprecatedAdvisor, EnumAdvisor, RegoAdvisor, SpanAttributePosition, StabilityAdvisor,
    TypeAdvisor,
};
use weaver_live_check::finding_modifier::FindingModifier;
use weaver_live_check::json_file_ingester::JsonFileIngester;
use weaver_live_check::json_stdin_ingester::JsonStdinIngester;
use weaver_live_check::live_checker::LiveChecker;
use weaver_live_check::otlp_logger::OtlpEmitter;
use weaver_live_check::sample_attribute::SampleAttribute;
use weaver_live_check::sample_metric::{DataPoints, SampleInstrument};
use weaver_live_check::sample_span::SampleSpan;
use weaver_live_check::text_file_ingester::TextFileIngester;
use weaver_live_check::text_stdin_ingester::TextStdinIngester;
use weaver_live_check::{
    CumulativeStatistics, DisabledStatistics, Error, Ingester, LiveCheckReport, LiveCheckRunner,
    LiveCheckStatistics, Sample, SampleRef, VersionedAttribute, VersionedRegistry, VersionedSignal,
};
use weaver_macros::weaver_command;
use weaver_semconv::schema_url::SchemaUrl;
use weaver_semconv::v1::attribute::PrimitiveOrArrayTypeSpec;
use weaver_semconv::v1::group::InstrumentSpec;
use weaver_semconv::v2::attribute::RequirementLevel;
use weaver_semconv::v2::signal_id::SignalId;

use crate::registry::cue::{cue_error, guard_cue_registry, CueRegistry};
#[cfg(feature = "legacy-jinja")]
use crate::registry::generate::generate_params_shared;
use crate::registry::generate::parse_key_val;
use crate::registry::{load_config, resolve_advice_policies, PolicyArgs, RegistryArgs};
use crate::weaver::WeaverEngine;
use crate::{DiagnosticArgs, ExitDirectives};
use weaver_config::WeaverCommand;

use super::otlp::admin::Report;
use super::otlp::otlp_ingester::OtlpIngester;
use super::otlp::receiver::OtlpAdmission;
use super::otlp::ListenerHandle;

/// Embedded default live check templates
#[cfg(feature = "legacy-jinja")]
pub(crate) static DEFAULT_LIVE_CHECK_TEMPLATES: Dir<'_> =
    include_dir!("$CARGO_MANIFEST_DIR/defaults/live_check_templates");

/// The input source
#[derive(Debug, Clone)]
enum InputSource {
    File(PathBuf),
    Stdin,
    Otlp,
}

impl From<String> for InputSource {
    fn from(s: String) -> Self {
        match s.to_lowercase().as_str() {
            "stdin" | "s" => InputSource::Stdin,
            "otlp" | "o" => InputSource::Otlp,
            _ => InputSource::File(PathBuf::from(s)),
        }
    }
}

/// The input format
#[derive(Debug, Clone)]
enum InputFormat {
    Text,
    Json,
}

impl From<String> for InputFormat {
    fn from(s: String) -> Self {
        match s.to_lowercase().as_str() {
            "json" | "js" => InputFormat::Json,
            _ => InputFormat::Text,
        }
    }
}

/// Validate live telemetry against a semantic convention registry.
#[weaver_command(
    section = "live-check",
    config_type = "::weaver_config::LiveCheckConfig",
    extra_config_only = "finding_filters,finding_level_overrides,matchers,coverage_include,coverage_exclude"
)]
#[derive(Debug, Args, WeaverCommand)]
pub struct RegistryLiveCheckArgs {
    /// Parameters to specify the semantic convention registry
    #[command(flatten)]
    #[shared(registry)]
    registry: RegistryArgs,

    /// Standalone CUE source for local JSON replay (repeat for multiple files).
    #[arg(long, conflicts_with = "registry")]
    cue_file: Option<Vec<PathBuf>>,

    /// Replay a local JSON span sample file using a flat local V2 YAML registry through CUE.
    /// Requires explicit -r, --v2, --skip-policies, and --cue-skip-live-advice.
    #[arg(long, requires = "cue_skip_live_advice", conflicts_with = "cue_file")]
    cue_local_directory: bool,

    /// Acknowledge that CUE replay omits bundled and custom Rego live advice.
    #[arg(
        long,
        conflicts_with_all = [
            "cue_illegal_namespace_advice",
            "cue_invalid_attribute_format_advice",
            "cue_namespace_shape_advice",
            "cue_invalid_metric_format_advice",
        ]
    )]
    cue_skip_live_advice: bool,

    /// Admit a bounded loopback OTLP stream of scalar spans with optional context against a frozen CUE model.
    #[arg(long, requires = "cue_file")]
    cue_otlp_spans: bool,

    /// Admit bounded loopback OTLP exports of one context-free integer gauge point.
    #[arg(
        long,
        requires_all = ["cue_file", "cue_skip_live_advice"],
        conflicts_with = "cue_otlp_spans"
    )]
    cue_otlp_integer_gauge: bool,

    /// Admit bounded loopback OTLP exports of up to 32 context-free integer or finite double gauge points.
    #[arg(
        long,
        requires_all = ["cue_file", "cue_skip_live_advice"],
        conflicts_with_all = ["cue_otlp_spans", "cue_otlp_integer_gauge"]
    )]
    cue_otlp_numeric_gauge: bool,

    /// Admit bounded loopback OTLP exports of up to 32 context-free cumulative counter points.
    #[arg(
        long,
        requires_all = ["cue_file", "cue_skip_live_advice"],
        conflicts_with_all = ["cue_otlp_spans", "cue_otlp_integer_gauge", "cue_otlp_numeric_gauge"]
    )]
    cue_otlp_cumulative_counter: bool,

    /// Enable CUE illegal-namespace advice for span attributes in replay or loopback OTLP; no Rego.
    #[arg(long, requires = "cue_file")]
    cue_illegal_namespace_advice: bool,

    /// Enable CUE invalid attribute name formatting advice for scalar span replay or loopback OTLP.
    #[arg(long, requires = "cue_file")]
    cue_invalid_attribute_format_advice: bool,

    /// Enable CUE missing and extended namespace advice for local scalar span replay.
    #[arg(long, requires = "cue_file")]
    cue_namespace_shape_advice: bool,

    /// Replay standalone metrics and scalar attributes with CUE format advice.
    #[arg(
        long,
        requires = "cue_file",
        conflicts_with_all = [
            "cue_otlp_spans",
            "cue_illegal_namespace_advice",
            "cue_invalid_attribute_format_advice",
            "cue_namespace_shape_advice",
        ]
    )]
    cue_invalid_metric_format_advice: bool,

    /// Apply an external CUE exact attribute-key policy to bounded local scalar span replay.
    #[arg(
        long,
        requires = "cue_file",
        conflicts_with_all = [
            "cue_skip_live_advice",
            "cue_illegal_namespace_advice",
            "cue_invalid_attribute_format_advice",
            "cue_namespace_shape_advice",
            "cue_invalid_metric_format_advice",
            "cue_otlp_spans",
            "cue_otlp_integer_gauge",
            "cue_otlp_numeric_gauge",
            "cue_otlp_cumulative_counter",
        ]
    )]
    cue_live_policy_file: Option<PathBuf>,

    /// Policy parameters
    #[command(flatten)]
    #[shared(policy)]
    policy: PolicyArgs,

    /// Parameters key=value, defined in the command line, to pass to the templates.
    /// The value must be a valid YAML value.
    #[arg(short = 'D', long, value_parser = parse_key_val)]
    pub param: Option<Vec<(String, Value)>>,

    /// Parameters, defined in a YAML file, to pass to the templates.
    #[arg(long)]
    pub params: Option<PathBuf>,

    /// Parameters to specify the diagnostic format.
    #[command(flatten)]
    #[shared(diagnostic)]
    pub diagnostic: DiagnosticArgs,

    /// Where to read the input telemetry from. {file path} | stdin | otlp
    #[arg(long)]
    #[config(default = "otlp")]
    input_source: Option<String>,

    /// The format of the input telemetry. text | json (not required for OTLP)
    #[arg(long)]
    #[config(default = "json")]
    input_format: Option<String>,

    /// Format used to render the report.
    /// Builtin formats: json, yaml, jsonl. Other values are template names (e.g. "ansi").
    #[arg(long)]
    #[config(default = "ansi")]
    format: Option<String>,

    /// Path to the directory where the templates are located.
    #[arg(long)]
    #[config(default = "live_check_templates")]
    templates: Option<PathBuf>,

    /// Disable stream mode (build report before rendering).
    #[arg(long, num_args = 0..=1, default_missing_value = "true")]
    #[config(default = "false")]
    no_stream: Option<bool>,

    /// Disable statistics accumulation. Useful for long-running sessions.
    #[arg(long, num_args = 0..=1, default_missing_value = "true")]
    #[config(default = "false")]
    no_stats: Option<bool>,

    /// Also search the base attribute definitions of the registry and its
    /// dependencies for an attribute that is not on the matched signal or its
    /// attribute groups.
    #[arg(long, num_args = 0..=1, default_missing_value = "true")]
    #[config(default = "false")]
    search_all_attributes: Option<bool>,

    /// Findings at this level or higher cause a non-zero exit code.
    /// Levels (highest→lowest): violation, improvement, information.
    /// Use `none` to never fail.
    #[arg(long)]
    #[config(default = "violation")]
    fail_on: Option<FailOnLevel>,

    /// Fail when the registry coverage is below this fraction (0 to 1).
    /// The `coverage` section of the config file scopes what is counted.
    #[arg(long)]
    #[config(path = "coverage.fail_below", optional)]
    fail_on_coverage_below: Option<f32>,

    /// Path to save generated artifacts. Use "none" to suppress output,
    /// "http" to serve the report at GET /report on the admin port until POST /shutdown
    /// (the inactivity timeout is then ignored).
    #[arg(short, long)]
    #[config]
    output: Option<PathBuf>,

    /// Address used by the gRPC and HTTP OTLP listeners and the admin port.
    #[clap(long)]
    #[config(path = "otlp.grpc_address")]
    otlp_grpc_address: Option<String>,

    /// Port used by the gRPC OTLP listener. 0 picks a free port.
    #[clap(long)]
    #[config(path = "otlp.grpc_port")]
    otlp_grpc_port: Option<u16>,

    /// Port used by the HTTP OTLP listener (binary protobuf). 0 picks a free port.
    #[clap(long)]
    #[config(path = "otlp.http_port")]
    otlp_http_port: Option<u16>,

    /// Enable OTLP log emission for live check policy findings.
    #[arg(long, num_args = 0..=1, default_missing_value = "true")]
    #[config(path = "emit.otlp_logs")]
    emit_otlp_logs: Option<bool>,

    /// OTLP endpoint for log emission. When not set here or in the config file,
    /// `OTEL_EXPORTER_OTLP_LOGS_ENDPOINT`, then `OTEL_EXPORTER_OTLP_ENDPOINT`,
    /// apply. The default is `http://localhost:4317`.
    #[arg(long)]
    #[config(path = "emit.otlp_logs_endpoint", optional)]
    otlp_logs_endpoint: Option<String>,

    /// Use stdout for OTLP log emission (debug mode).
    #[arg(long, num_args = 0..=1, default_missing_value = "true")]
    #[config(path = "emit.otlp_logs_stdout")]
    otlp_logs_stdout: Option<bool>,

    /// Port used by the HTTP admin port (endpoints: /health, /stop, /report, /shutdown).
    #[clap(long)]
    #[config(path = "otlp.admin_port")]
    admin_port: Option<u16>,

    /// Max inactivity time in seconds before stopping the listener.
    #[clap(long)]
    #[config(path = "otlp.inactivity_timeout")]
    inactivity_timeout: Option<u64>,

    /// Advice policies file, directory or virtual directory. Set this to override the default policies; `builtin://otel.rego` adds them back. Can be specified multiple times.
    #[arg(long)]
    #[config]
    advice_policies: Option<Vec<VirtualDirectoryPath>>,

    /// Virtual directory, file, or glob pattern pointing to additional JSON/YAML files to load into OPA rego data (other extensions are ignored). Files are nested in OPA data using their relative path inside the glob base directory (e.g. schemas/user.json is loaded at data.user).
    #[arg(long)]
    #[config]
    advice_data: Option<VirtualDirectoryPath>,

    /// Advice preprocessor. A jq script to preprocess the registry data before passing to rego.
    #[arg(long)]
    #[config]
    advice_preprocessor: Option<PathBuf>,
}

fn default_advisors() -> Vec<Box<dyn Advisor>> {
    vec![
        Box::new(DeprecatedAdvisor),
        Box::new(StabilityAdvisor),
        Box::new(TypeAdvisor),
        Box::new(EnumAdvisor),
    ]
}

/// Where the OTLP SDK sends finding logs: the configured endpoint, then
/// `OTEL_EXPORTER_OTLP_LOGS_ENDPOINT`, then `OTEL_EXPORTER_OTLP_ENDPOINT`, then
/// the default. This mirrors the SDK, which does not expose the value it picks.
fn logs_endpoint(configured: Option<&str>, env: impl Fn(&str) -> Option<String>) -> String {
    let from_env = |var: &str| env(var).filter(|value| !value.is_empty());
    configured
        .filter(|value| !value.is_empty())
        .map(str::to_owned)
        .or_else(|| from_env("OTEL_EXPORTER_OTLP_LOGS_ENDPOINT"))
        .or_else(|| from_env("OTEL_EXPORTER_OTLP_ENDPOINT"))
        .unwrap_or_else(|| DEFAULT_OTLP_ENDPOINT.to_owned())
}

/// True when `endpoint` reaches the `listener` of this process: the same port
/// on a loopback or unspecified host, or on the listener's own address.
/// Host names other than `localhost` are not resolved. An endpoint that does
/// not parse is left to the exporter to report.
fn is_own_listener(endpoint: &str, listener: SocketAddr) -> bool {
    let Ok(uri) = endpoint.parse::<Uri>() else {
        return false;
    };
    let Some(host) = uri.host() else {
        return false;
    };
    // Without a scheme the SDK uses https.
    let default_port = if uri.scheme_str() == Some("http") {
        80
    } else {
        443
    };
    if uri.port_u16().unwrap_or(default_port) != listener.port() {
        return false;
    }
    if host.eq_ignore_ascii_case("localhost") {
        return true;
    }
    host.trim_start_matches('[')
        .trim_end_matches(']')
        .parse::<IpAddr>()
        .is_ok_and(|ip| ip.is_loopback() || ip.is_unspecified() || ip == listener.ip())
}

/// Generate output for a complete report - handles line-oriented special case
fn generate_report(
    output: &mut OutputProcessor,
    samples: Vec<Sample>,
    stats: LiveCheckStatistics,
) -> Result<(), weaver_forge::error::Error> {
    // Special handling: one line per sample, stats at end
    if output.is_line_oriented() {
        for sample in &samples {
            output.generate(sample)?;
        }
        match stats {
            LiveCheckStatistics::Cumulative(_) => output.generate(&stats),
            LiveCheckStatistics::Disabled(_) => Ok(()),
        }
    } else {
        let report = LiveCheckReport {
            samples,
            statistics: stats,
        };
        output.generate(&report)
    }
}

/// The most unseen names a coverage failure lists.
const MAX_UNSEEN_LISTED: usize = 20;

/// The first unseen names, and how many were left out.
fn unseen_summary(unseen: &[&str]) -> String {
    let listed = unseen
        .iter()
        .take(MAX_UNSEEN_LISTED)
        .copied()
        .collect::<Vec<_>>()
        .join(", ");
    match unseen.len().saturating_sub(MAX_UNSEEN_LISTED) {
        0 => listed,
        more => format!("{listed}, and {more} more"),
    }
}

// Forge's binding serde shapes flatten strict nested structs and
// is not self-deserializable. Use an explicit transport shape for bindings.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct CueReplayRegistry {
    schema_url: SchemaUrl,
    attributes: Vec<Attribute>,
    spans: Vec<CueReplaySpan>,
    #[serde(default)]
    metrics: Vec<CueReplayMetric>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct CueReplayMetric {
    metric: Metric,
    attributes: Vec<CueReplayBinding>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct CueReplaySpan {
    id: SignalId,
    span: Span,
    attributes: Vec<CueReplayBinding>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct CueReplayBinding {
    base: Attribute,
    requirement_level: RequirementLevel,
    sampling_relevant: Option<bool>,
}

impl From<CueReplayRegistry> for ForgeResolvedRegistry {
    fn from(input: CueReplayRegistry) -> Self {
        let (spans, aliases) = input
            .spans
            .into_iter()
            .map(|item| {
                let mut span = item.span;
                span.attributes = item
                    .attributes
                    .into_iter()
                    .map(|attr| SpanAttribute {
                        base: attr.base,
                        requirement_level: attr.requirement_level,
                        sampling_relevant: attr.sampling_relevant,
                    })
                    .collect();
                let alias = SpanRefinement {
                    id: item.id,
                    span: span.clone(),
                };
                (span, alias)
            })
            .unzip();
        let (metrics, metric_aliases) = input
            .metrics
            .into_iter()
            .map(|item| {
                let mut metric = item.metric;
                metric.attributes = item
                    .attributes
                    .into_iter()
                    .map(|attr| MetricAttribute {
                        base: attr.base,
                        requirement_level: attr.requirement_level,
                    })
                    .collect();
                let alias = MetricRefinement {
                    id: metric.name.clone(),
                    metric: metric.clone(),
                };
                (metric, alias)
            })
            .unzip();
        ForgeResolvedRegistry {
            schema_url: input.schema_url.clone(),
            registry: Registry {
                attributes: input.attributes,
                attribute_groups: Vec::new(),
                metrics,
                spans,
                events: Vec::new(),
                entities: Vec::new(),
            },
            refinements: Refinements {
                metrics: metric_aliases,
                spans: aliases,
                events: Vec::new(),
                entities: Vec::new(),
            },
            dependencies: BTreeMap::new(),
            dependency_graph: BTreeMap::from([(input.schema_url, Vec::new())]),
        }
    }
}

impl RegistryLiveCheckArgs {
    fn has_cue_otlp_gauge(&self) -> bool {
        self.cue_otlp_integer_gauge || self.cue_otlp_numeric_gauge
    }

    fn has_cue_otlp_number_metric(&self) -> bool {
        self.has_cue_otlp_gauge() || self.cue_otlp_cumulative_counter
    }

    fn has_cue_live_advice(&self) -> bool {
        self.cue_illegal_namespace_advice
            || self.cue_invalid_attribute_format_advice
            || self.cue_namespace_shape_advice
            || self.cue_invalid_metric_format_advice
            || self.cue_live_policy_file.is_some()
    }
}

const LOCAL_LIVE_POLICY_BYTES: u64 = 64 * 1024;
const LOCAL_LIVE_SAMPLE_BYTES: u64 = 1024 * 1024;

fn read_bounded_local(path: &Path, limit: u64, kind: &str) -> Result<Vec<u8>, DiagnosticMessages> {
    let metadata = fs::symlink_metadata(path).map_err(cue_error)?;
    if !metadata.is_file() || metadata.len() > limit {
        return Err(cue_error(format!(
            "{kind} must be a regular local file of at most {limit} bytes"
        )));
    }
    let mut data = Vec::new();
    let _ = fs::File::open(path)
        .map_err(cue_error)?
        .take(limit + 1)
        .read_to_end(&mut data)
        .map_err(cue_error)?;
    if data.len() as u64 > limit {
        return Err(cue_error(format!("{kind} exceeds the {limit}-byte limit")));
    }
    Ok(data)
}

fn load_local_live_policy(path: &Path) -> Result<String, DiagnosticMessages> {
    if path.extension().and_then(|ext| ext.to_str()) != Some("cue") {
        return Err(cue_error("expected a local CUE live policy file"));
    }
    let data = read_bounded_local(path, LOCAL_LIVE_POLICY_BYTES, "CUE live policy")?;
    let stage = tempfile::tempdir().map_err(cue_error)?;
    let contract = stage.path().join("contract.cue");
    let policy = stage.path().join("policy.cue");
    fs::write(
        &contract,
        include_str!("../../cue-native/live-organization-policy-config.cue"),
    )
    .map_err(cue_error)?;
    fs::write(&policy, data).map_err(cue_error)?;
    let exported = super::cue_directory_check::run(
        stage.path(),
        Command::new("cue")
            .args(["export", "--out", "json"])
            .arg(contract)
            .arg(policy),
        "could not evaluate CUE live policy",
    )?;
    let value: Value = serde_json::from_slice(&exported).map_err(cue_error)?;
    // Reject extra public fields instead of selecting only a permissive
    // projection. The author file never shares the model or sample inputs.
    let Some(envelope) = value.as_object() else {
        return Err(cue_error("CUE live policy must export an object"));
    };
    let Some(rules) = envelope
        .get("liveAdvicePolicy")
        .and_then(|value| value.get("forbidden"))
        .and_then(Value::as_object)
        .filter(|rules| envelope.len() == 1 && (1..=64).contains(&rules.len()))
    else {
        return Err(cue_error(
            "CUE live policy must export only liveAdvicePolicy with 1–64 forbidden keys",
        ));
    };
    let concrete = serde_json::to_string(rules).map_err(cue_error)?;
    Ok(format!(
        "package registry\n_orgAdviceDefinition: close({{liveAdvicePolicy: close({{forbidden: close({concrete})}})}})\n"
    ))
}

fn cue_replay_registry(
    args: &RegistryLiveCheckArgs,
    cmd: &CommandConfig<LiveCheckConfig>,
    cfg: Option<&WeaverConfig>,
    input_source: &InputSource,
    input_format: &InputFormat,
    diag_msgs: &mut DiagnosticMessages,
) -> Result<Option<(ForgeResolvedRegistry, CueRegistry)>, DiagnosticMessages> {
    let local = if args.cue_local_directory {
        let Some(VirtualDirectoryPath::LocalFolder { path }) = &args.registry.registry else {
            return Err(cue_error(
                "local CUE replay requires explicit -r with a flat local directory",
            ));
        };
        if args.registry.v2 != Some(true)
            || args.policy.skip_policies != Some(true)
            || args.input_source.is_none()
            || args.input_format.as_deref() != Some("json")
            || args.format.as_deref() != Some("json")
            || cfg.is_some_and(|c| {
                c.registry.path.is_some() || c.policy.display_policy_coverage.is_some()
            })
            || args.policy.display_policy_coverage.is_some()
            || args.diagnostic.to_effective(cfg).diagnostic_stdout
            || weaver_common::diagnostic::is_future_mode_enabled()
        {
            return Err(cue_error("local CUE replay requires explicit --v2, --skip-policies, --input-source FILE, --input-format json, and --format json; no source overrides and diagnostics on stderr"));
        }
        Some(Path::new(path))
    } else {
        None
    };
    let files = args.cue_file.as_deref();
    if files.is_none() && local.is_none() {
        return Ok(None);
    }
    if !args.cue_skip_live_advice && !args.has_cue_live_advice() {
        return Err(cue_error(
            "CUE replay requires --cue-skip-live-advice or explicit CUE advice via --cue-illegal-namespace-advice, --cue-invalid-attribute-format-advice, --cue-namespace-shape-advice, --cue-invalid-metric-format-advice, or --cue-live-policy-file",
        ));
    }
    if let Some(files) = files {
        guard_cue_registry(
            files,
            None,
            cmd.registry.v2,
            &cmd.policy,
            &args.registry,
            &args.policy,
            cfg,
        )?;
    }
    if args.policy.policies.is_some()
        || args.policy.policy_timeout.is_some()
        || cmd.policy.display_policy_coverage
        || cfg.is_some_and(|c| {
            c.policy.paths.is_some()
                || c.policy.timeout.is_some()
                || c.policy.finding_filters.is_some()
        })
    {
        return Err(cue_error(
            "CUE replay does not accept legacy registry policies",
        ));
    }
    let config = &cmd.config;
    if config.advice_policies.is_some()
        || config.advice_data.is_some()
        || config.advice_preprocessor.is_some()
    {
        return Err(cue_error(
            "CUE replay does not accept legacy live advice options",
        ));
    }
    if cmd.registry.include_unreferenced
        || cmd.registry.follow_symlinks
        || !cmd.resolve.schema_url_overrides.is_empty()
    {
        return Err(cue_error(
            "CUE replay does not accept legacy resolution options",
        ));
    }
    if config.emit.otlp_logs
        || config.emit.otlp_logs_stdout
        || config.emit.otlp_logs_endpoint.is_some()
    {
        return Err(cue_error("CUE replay does not emit OTLP logs"));
    }
    if !args.cue_otlp_spans
        && !args.has_cue_otlp_number_metric()
        && (config.otlp != LiveCheckOtlpConfig::default()
            || args.otlp_grpc_address.is_some()
            || args.otlp_grpc_port.is_some()
            || args.otlp_http_port.is_some()
            || args.admin_port.is_some()
            || args.inactivity_timeout.is_some())
    {
        return Err(cue_error(
            "CUE replay does not accept OTLP listener options",
        ));
    }
    if !config.format.eq_ignore_ascii_case("json")
        || config.output.is_some()
        || args.templates.is_some()
        || config.templates != Path::new("live_check_templates")
        || args.params.is_some()
        || args.param.is_some()
    {
        return Err(cue_error(
            "CUE replay requires built-in JSON on stdout without templates",
        ));
    }
    if args.cue_invalid_metric_format_advice && !config.matchers.is_empty() {
        return Err(cue_error(
            "CUE metric replay does not accept custom matchers",
        ));
    }
    if config
        .matchers
        .iter()
        .any(|rule| rule.sample_type != MatcherSampleType::Span)
    {
        return Err(cue_error("CUE replay supports only span matchers"));
    }
    if args.has_cue_otlp_number_metric() && !config.matchers.is_empty() {
        let lane = if args.cue_otlp_cumulative_counter {
            "counter"
        } else {
            "gauge"
        };
        return Err(cue_error(format!(
            "CUE OTLP {lane} does not accept custom matchers"
        )));
    }
    if args.cue_otlp_spans || args.has_cue_otlp_number_metric() {
        let lane = if args.cue_otlp_spans {
            "spans"
        } else if args.cue_otlp_cumulative_counter {
            "cumulative counters"
        } else if args.cue_otlp_numeric_gauge {
            "numeric gauges"
        } else {
            "integer gauge"
        };
        if !matches!(input_source, InputSource::Otlp)
            || !matches!(input_format, InputFormat::Json)
            || config.no_stream
        {
            return Err(cue_error(format!(
                "CUE OTLP {lane} require --input-source otlp, --input-format json, and streaming JSON"
            )));
        }
        if args.cue_namespace_shape_advice {
            return Err(cue_error(
                "CUE OTLP spans do not support --cue-namespace-shape-advice",
            ));
        }
        if config.otlp.grpc_address != "127.0.0.1" {
            return Err(cue_error(format!(
                "CUE OTLP {lane} require loopback address 127.0.0.1"
            )));
        }
        if !(1..=60).contains(&config.otlp.inactivity_timeout) {
            return Err(cue_error(format!(
                "CUE OTLP {lane} require a 1–60 second inactivity timeout"
            )));
        }
    } else {
        let (InputSource::File(path), InputFormat::Json) = (input_source, input_format) else {
            return Err(cue_error("CUE replay requires a local JSON sample file"));
        };
        if !fs::metadata(path)
            .map_err(|e| cue_error(format!("could not read sample file {path:?}: {e}")))?
            .is_file()
        {
            return Err(cue_error("CUE replay requires a regular JSON sample file"));
        }
    }
    if args.cue_invalid_metric_format_advice || args.has_cue_otlp_number_metric() {
        let mut projections = vec![
            (
                "live_metric_replay.cue",
                include_str!("../../cue-native/live-metric-replay.cue"),
            ),
            (
                "live_namespace_rule.cue",
                include_str!("../../cue-native/live-namespace-rule.cue"),
            ),
        ];
        let projection = if args.has_cue_otlp_gauge() {
            projections.push((
                "live_otlp_integer_gauge.cue",
                include_str!("../../cue-native/live-otlp-integer-gauge.cue"),
            ));
            "liveOtlpIntegerGaugeRegistry"
        } else if args.cue_otlp_cumulative_counter {
            projections.push((
                "live_otlp_cumulative_counter.cue",
                include_str!("../../cue-native/live-otlp-cumulative-counter.cue"),
            ));
            "liveOtlpCumulativeCounterRegistry"
        } else {
            "liveMetricReplayRegistry"
        };
        let files = files.ok_or_else(|| cue_error("advanced CUE replay requires --cue-file"))?;
        let registry = CueRegistry::snapshot(files, None, &projections)?;
        let _ = registry.validate()?;
        let input: CueReplayRegistry = registry.export(projection)?;
        return Ok(Some((input.into(), registry)));
    }
    let mut projections = vec![(
        "live_check.cue",
        include_str!("../../cue-native/live-check.cue"),
    )];
    if args.has_cue_live_advice() {
        projections.push((
            "live_advice.cue",
            include_str!("../../cue-native/live-advice.cue"),
        ));
    }
    if args.cue_invalid_attribute_format_advice {
        projections.push((
            "live_advice_format.cue",
            include_str!("../../cue-native/live-advice-format.cue"),
        ));
    }
    if args.cue_namespace_shape_advice {
        projections.push((
            "live_namespace_rule.cue",
            include_str!("../../cue-native/live-namespace-rule.cue"),
        ));
        projections.push((
            "live_advice_namespace_shape.cue",
            include_str!("../../cue-native/live-advice-namespace-shape.cue"),
        ));
    }
    let live_policy = args
        .cue_live_policy_file
        .as_deref()
        .map(load_local_live_policy)
        .transpose()?;
    if let Some(source) = &live_policy {
        projections.extend([
            (
                "live_organization_policy.cue",
                include_str!("../../cue-native/live-organization-policy.cue"),
            ),
            ("live_organization_policy_data.cue", source.as_str()),
        ]);
    }
    let mut registry = if let Some(path) = local {
        let (registry, warnings) = super::cue_directory_check::snapshot_local_with_policy(
            path,
            true,
            None,
            &projections,
            Some("local CUE replay"),
        )?;
        diag_msgs.extend(warnings);
        registry
    } else {
        let files = files.ok_or_else(|| cue_error("CUE replay requires --cue-file"))?;
        if live_policy.is_some() {
            CueRegistry::snapshot_offline(files, None, &projections)?
        } else {
            CueRegistry::snapshot(files, None, &projections)?
        }
    };
    if let Some(warnings) = registry.validate()?.filter(|_| local.is_some()) {
        diag_msgs.extend(warnings);
    }
    if args.cue_otlp_spans && args.has_cue_live_advice() {
        // Run the same projection before listening. Unknown observations are
        // supplied by the host only after valid frames enter the queue.
        let keys = BTreeMap::new();
        let _ = cue_otlp_findings_for_keys(&mut registry, &keys, args)?;
    }
    let input: CueReplayRegistry = registry.export("liveCheckRegistry")?;
    Ok(Some((input.into(), registry)))
}

type CueFindingsByKey = BTreeMap<String, Vec<PolicyFinding>>;

fn cue_otlp_findings_for_keys(
    snapshot: &mut CueRegistry,
    keys: &BTreeMap<&str, bool>,
    args: &RegistryLiveCheckArgs,
) -> Result<CueFindingsByKey, DiagnosticMessages> {
    snapshot.attach_live_advice_keys(keys)?;
    let mut combined: CueFindingsByKey = keys
        .keys()
        .map(|key| ((*key).to_owned(), Vec::new()))
        .collect();
    for (selected, projection) in [
        (args.cue_illegal_namespace_advice, "liveAdviceByAttribute"),
        (
            args.cue_invalid_attribute_format_advice,
            "liveAttributeFormatAdviceByAttribute",
        ),
    ] {
        if selected {
            let findings: CueFindingsByKey = snapshot.export(projection)?;
            replay_key_coverage(&findings, keys)?;
            for (key, rows) in findings {
                combined.entry(key).or_default().extend(rows);
            }
        }
    }
    Ok(combined)
}

/// Attach batched CUE findings to individual occurrences before the normal
/// finding filter, stats, and threshold paths. No policy decisions live here.
enum CueReplayAdvisor {
    ByKey(CueFindingsByKey),
    OtlpSpanByKey(Rc<RefCell<CueFindingsByKey>>),
    NamespaceShape(BTreeMap<String, CueNamespaceShapeAdvice>),
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct CueNamespaceShapeAdvice {
    missing_namespace: Vec<PolicyFinding>,
    bound_extensions: Vec<PolicyFinding>,
    unbound_extensions: Vec<PolicyFinding>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct CueMetricReplayAdvisor {
    metrics: CueFindingsByKey,
    attributes: CueFindingsByKey,
    #[serde(skip)]
    namespaces: BTreeMap<String, CueNamespaceShapeAdvice>,
}

impl Advisor for CueMetricReplayAdvisor {
    fn advise(
        &mut self,
        sample: SampleRef<'_>,
        signal: &Sample,
        registry_attribute: Option<Rc<VersionedAttribute>>,
        _registry_group: Option<Rc<VersionedSignal>>,
        _otlp_emitter: Option<Rc<OtlpEmitter>>,
    ) -> Result<Vec<PolicyFinding>, Error> {
        let (by_key, name) = match sample {
            SampleRef::Metric(metric) => (&self.metrics, &metric.name),
            SampleRef::Attribute(attribute) => (&self.attributes, &attribute.name),
            _ => return Ok(Vec::new()),
        };
        let mut findings = by_key
            .get(name)
            .ok_or_else(|| Error::AdviceError {
                error: format!("Missing CUE metric replay advice evaluation for '{name}'"),
            })?
            .clone();
        if matches!(sample, SampleRef::Attribute(_)) && matches!(signal, Sample::Metric(_)) {
            let row = self
                .namespaces
                .get(name)
                .ok_or_else(|| Error::AdviceError {
                    error: format!("Missing CUE metric namespace advice evaluation for '{name}'"),
                })?;
            let extensions = if registry_attribute.is_some() {
                &row.bound_extensions
            } else {
                &row.unbound_extensions
            };
            findings.extend(row.missing_namespace.iter().chain(extensions).cloned());
        }
        for finding in &mut findings {
            finding.signal_type = signal.signal_type();
            finding.signal_name = signal.signal_name();
        }
        Ok(findings)
    }
}

fn prepare_metric_replay(
    snapshot: &mut CueRegistry,
    ingester: impl Iterator<Item = Sample>,
) -> Result<(Vec<Sample>, CueMetricReplayAdvisor), DiagnosticMessages> {
    let samples: Vec<_> = ingester.collect();
    let mut metrics = BTreeMap::new();
    let mut attributes = BTreeMap::new();
    for sample in &samples {
        match sample {
            Sample::Metric(metric) => {
                let _ = metrics.insert(metric.name.as_str(), true);
                if let Some(data_points) = &metric.data_points {
                    let points = match data_points {
                        DataPoints::Number(points)
                            if !points.is_empty()
                                && points.len() <= 32
                                && matches!(
                                    metric.instrument,
                                    SampleInstrument::Supported(
                                        InstrumentSpec::Counter
                                            | InstrumentSpec::UpDownCounter
                                            | InstrumentSpec::Gauge
                                    )
                                )
                                && points.iter().all(|point| {
                                    (point.value.is_i64() || point.value.is_f64())
                                        && point.exemplars.is_empty()
                                        && point.attributes.len() <= 32
                                        && !point.attributes.iter().any(non_scalar_attribute)
                                }) =>
                        {
                            points
                        }
                        _ => {
                            return Err(cue_error(
                                "CUE metric replay supports only standalone metrics without data points and standalone scalar attributes, or counter, up-down counter, and gauge metrics with 1–32 numeric data points, at most 32 scalar attributes per point, and no exemplars",
                            ));
                        }
                    };
                    for attribute in points.iter().flat_map(|point| &point.attributes) {
                        let _ = attributes.insert(attribute.name.as_str(), true);
                    }
                }
            }
            Sample::Attribute(attribute) if !non_scalar_attribute(attribute) => {
                let _ = attributes.insert(attribute.name.as_str(), true);
            }
            _ => {
                return Err(cue_error(
                    "CUE metric replay supports only standalone metrics without data points and standalone scalar attributes, or metrics with bounded numeric data points",
                ));
            }
        }
    }
    snapshot.attach_metric_replay_observations(&metrics, &attributes)?;
    let mut advisor: CueMetricReplayAdvisor = snapshot.export("liveMetricReplayAdvice")?;
    advisor.namespaces = snapshot.export("liveMetricNamespaceShapeByAttribute")?;
    replay_key_coverage(&advisor.namespaces, &attributes)?;
    replay_key_coverage(&advisor.metrics, &metrics)?;
    replay_key_coverage(&advisor.attributes, &attributes)?;
    Ok((samples, advisor))
}

fn replay_key_coverage<T>(
    findings: &BTreeMap<String, T>,
    keys: &BTreeMap<&str, bool>,
) -> Result<(), DiagnosticMessages> {
    if !findings.keys().map(String::as_str).eq(keys.keys().copied()) {
        return Err(cue_error(
            "live advice did not cover the exact replay observation keys",
        ));
    }
    Ok(())
}

impl Advisor for CueReplayAdvisor {
    fn advise(
        &mut self,
        sample: SampleRef<'_>,
        signal: &Sample,
        registry_attribute: Option<Rc<VersionedAttribute>>,
        _registry_group: Option<Rc<VersionedSignal>>,
        _otlp_emitter: Option<Rc<OtlpEmitter>>,
    ) -> Result<Vec<PolicyFinding>, Error> {
        let SampleRef::Attribute(attribute) = sample else {
            return Ok(Vec::new());
        };
        let missing = || Error::AdviceError {
            error: format!("Missing CUE advice evaluation for '{}'", attribute.name),
        };
        let mut findings = match self {
            Self::ByKey(by_key) => by_key.get(&attribute.name).ok_or_else(missing)?.clone(),
            Self::OtlpSpanByKey(by_key) => {
                if !matches!(signal, Sample::Span(_)) {
                    // Standalone resource/scope context keeps only base checks.
                    return Ok(Vec::new());
                }
                by_key
                    .borrow()
                    .get(&attribute.name)
                    .ok_or_else(missing)?
                    .clone()
            }
            Self::NamespaceShape(by_key) => {
                let row = by_key.get(&attribute.name).ok_or_else(missing)?;
                let extensions = if registry_attribute.is_some() {
                    &row.bound_extensions
                } else {
                    &row.unbound_extensions
                };
                row.missing_namespace
                    .iter()
                    .chain(extensions)
                    .cloned()
                    .collect()
            }
        };
        for finding in &mut findings {
            finding.signal_type = signal.signal_type();
            finding.signal_name = signal.signal_name();
        }
        Ok(findings)
    }
}

/// Capture the actual indexed Advisor handoff without introducing a second
/// matcher pass or a separate lookup implementation.
#[derive(Default)]
struct SpanEventLookupEvidence {
    spans: Vec<Value>,
    lookups: Rc<RefCell<BTreeMap<String, Value>>>,
}

struct SpanEventLookupObserver(Rc<RefCell<BTreeMap<String, Value>>>);

impl Advisor for SpanEventLookupObserver {
    fn advise(
        &mut self,
        _sample: SampleRef<'_>,
        _signal: &Sample,
        _definition: Option<Rc<VersionedAttribute>>,
        _registry_group: Option<Rc<VersionedSignal>>,
        _otlp_emitter: Option<Rc<OtlpEmitter>>,
    ) -> Result<Vec<PolicyFinding>, Error> {
        Ok(Vec::new())
    }

    fn advise_span_attribute(
        &mut self,
        position: SpanAttributePosition,
        attribute: &SampleAttribute,
        _signal: &Sample,
        definition: Option<Rc<VersionedAttribute>>,
        _registry_group: Option<Rc<VersionedSignal>>,
        _otlp_emitter: Option<Rc<OtlpEmitter>>,
    ) -> Result<Vec<PolicyFinding>, Error> {
        let prefix = match position.event_index {
            Some(event) => format!("span:{}/event:{event}", position.span_index),
            None => format!("span:{}", position.span_index),
        };
        let id = format!("{prefix}/attribute:{}", position.attribute_index);
        let row = json!({"attributeKey": attribute.name, "hit": definition.is_some()});
        if self.0.borrow_mut().insert(id.clone(), row).is_some() {
            return Err(Error::AdviceError {
                error: format!("Duplicate CUE replay lookup evidence for {id}"),
            });
        }
        Ok(Vec::new())
    }
}

fn non_scalar_attribute(attr: &SampleAttribute) -> bool {
    matches!(&attr.value, Some(Value::Array(_) | Value::Object(_)))
        || matches!(&attr.r#type, Some(kind) if !matches!(kind,
            PrimitiveOrArrayTypeSpec::Boolean
            | PrimitiveOrArrayTypeSpec::Int
            | PrimitiveOrArrayTypeSpec::Double
            | PrimitiveOrArrayTypeSpec::String
        ))
}

fn replay_attribute_keys(span: &SampleSpan) -> impl Iterator<Item = &str> {
    span.attributes
        .iter()
        .chain(span.span_events.iter().flat_map(|event| &event.attributes))
        .map(|attribute| attribute.name.as_str())
}

fn key_only_attributes(attrs: &[SampleAttribute]) -> Vec<Value> {
    attrs.iter().map(|attr| json!({"key": attr.name})).collect()
}

fn key_only_span(span: &SampleSpan) -> Value {
    json!({
        "name": span.name,
        "attributes": key_only_attributes(&span.attributes),
        "events": span.span_events.iter().map(|event| json!({
            "name": event.name,
            "attributes": key_only_attributes(&event.attributes),
        })).collect::<Vec<_>>(),
    })
}

/// Perform a live check on sample data by comparing it to a semantic convention registry.
pub(crate) fn command(
    args: &RegistryLiveCheckArgs,
    cfg: Option<&WeaverConfig>,
    vdir_loader: &VirtualDirectoryLoader,
) -> Result<ExitDirectives, DiagnosticMessages> {
    let mut exit_code = 0;

    let cmd_config = load_config(args, cfg)?;
    // Registry --skip-policies does not disable the separate default live advice.
    // Decide before creating an output processor, reading input, or booting OTLP.
    // The checker dependency can have Rego via Cargo feature unification
    // while this CLI and its live runtime are built without it.
    if args.cue_skip_live_advice && args.cue_file.is_none() && !args.cue_local_directory {
        return Err(cue_error(
            "--cue-skip-live-advice requires --cue-file or --cue-local-directory",
        ));
    }
    if args.cue_file.is_none() && !args.cue_local_directory && !cfg!(feature = "legacy-rego") {
        return Err(crate::registry::Error::Config {
            error: "Legacy live-check advice requires the legacy-rego build feature; \
                    --skip-policies only skips registry policy evaluation. \
                    Use explicitly scoped CUE replay or a build with legacy-rego."
                .to_owned(),
        }
        .into());
    }
    let config = &cmd_config.config;
    if config.advice_preprocessor.is_some()
        && args.cue_live_policy_file.is_none()
        && !args.cue_local_directory
    {
        weaver_forge::require_jq()?;
    }
    let input_source = InputSource::from(config.input_source.clone());
    let input_format = InputFormat::from(config.input_format.clone());
    let mut diag_msgs = DiagnosticMessages::empty();
    let cue_registry = cue_replay_registry(
        args,
        &cmd_config,
        cfg,
        &input_source,
        &input_format,
        &mut diag_msgs,
    )?;
    let cue_replay = cue_registry.is_some();
    let registry_args = cmd_config.registry;
    let policy_args = cmd_config.policy;

    if config.no_stats && config.coverage.fail_below.is_some() {
        return Err(DiagnosticMessages::from(crate::registry::Error::Config {
            error: "--fail-on-coverage-below needs statistics; remove --no-stats.".to_owned(),
        }));
    }

    // Detect --output http mode
    let is_http_output = config
        .output
        .as_ref()
        .is_some_and(|p| p.to_str() == Some("http"));

    if is_http_output && !matches!(&input_source, InputSource::Otlp) {
        return Err(DiagnosticMessages::from(Error::OutputError {
            error: "--output http is only valid with --input otlp".to_owned(),
        }));
    }

    // For http output, create the processor in stdout mode (used for format/template config)
    let target = if is_http_output {
        OutputTarget::Stdout
    } else {
        OutputTarget::from_optional_dir(config.output.as_ref())
    };
    let mut output = if cue_replay {
        OutputProcessor::new_builtin(&config.format, "live_check", target)?
    } else {
        #[cfg(feature = "legacy-jinja")]
        {
            OutputProcessor::new(
                &config.format,
                "live_check",
                Some(&DEFAULT_LIVE_CHECK_TEMPLATES),
                Some(config.templates.clone()),
                target,
                generate_params_shared(&args.param, &args.params)?,
            )?
        }
        #[cfg(not(feature = "legacy-jinja"))]
        {
            // Keep override detection: a matching template named JSON or YAML
            // must fail rather than silently selecting the builtin serializer.
            // Do not read template parameter files in the restricted build.
            if args.params.is_some() || args.param.is_some() {
                return Err(weaver_forge::error::Error::JinjaUnavailable.into());
            }
            OutputProcessor::new(
                &config.format,
                "live_check",
                None,
                Some(config.templates.clone()),
                target,
                weaver_forge::config::Params::default(),
            )?
        }
    };

    info!("Weaver Registry Live Check");

    let mut cue_advice_snapshot = None;
    let registry = if let Some((registry, snapshot)) = cue_registry {
        if args.has_cue_live_advice() {
            cue_advice_snapshot = Some(snapshot);
        }
        VersionedRegistry::V2(Box::new(registry))
    } else {
        info!("Resolving registry `{}`", registry_args.registry);
        let weaver = WeaverEngine::new(
            &registry_args,
            &policy_args,
            &cmd_config.resolve,
            vdir_loader,
        );
        match weaver.load_and_resolve_main(&mut diag_msgs)? {
            crate::weaver::Resolved::V2(resolved_v2) => {
                resolved_v2.check_after_resolution_policy(&mut diag_msgs)?;
                VersionedRegistry::V2(Box::new(resolved_v2.into_template_schema()))
            }
            crate::weaver::Resolved::V1(resolved_v1) => {
                resolved_v1.check_after_resolution_policy(&mut diag_msgs)?;
                VersionedRegistry::V1(Box::new(resolved_v1.into_template_schema()))
            }
        }
    };
    // Create the live checker with advisors
    let mut live_checker = LiveChecker::new(Arc::new(registry), default_advisors());

    live_checker.finding_modifier =
        FindingModifier::from_rules(&config.finding_filters, &config.finding_level_overrides)?;

    live_checker.set_matchers(&config.matchers)?;

    if config.search_all_attributes {
        live_checker.search_all_attributes()?;
    }

    live_checker.set_coverage(&config.coverage)?;

    if !cue_replay {
        let (advice_policies, _advice_policies_dirs) = resolve_advice_policies(
            config.advice_policies.as_deref().unwrap_or_default(),
            vdir_loader,
        )?;

        let advice_data_dir = vdir_loader
            .open_opt(config.advice_data.as_ref())
            .map_err(DiagnosticMessages::from_error)?;

        let data_pattern = advice_data_dir
            .as_ref()
            .map(|v| v.path_str().map(ToOwned::to_owned))
            .transpose()
            .map_err(DiagnosticMessages::from_error)?;

        let rego_advisor = RegoAdvisor::new(
            &live_checker,
            &advice_policies,
            &config.advice_preprocessor,
            &data_pattern,
        )?
        .with_policy_timeout(policy_args.timeout.as_duration());
        live_checker.add_advisor(Box::new(rego_advisor));
    }

    // One per-occurrence map, initialized before starting the listener. The
    // same LiveChecker applies ordinary filters and accounting per occurrence;
    // only the CUE projection decides whether a key violates the rule.
    let otlp_advice = (args.cue_otlp_spans && args.has_cue_live_advice())
        .then(|| Rc::new(RefCell::new(CueFindingsByKey::new())));
    if let Some(findings) = &otlp_advice {
        live_checker.add_advisor(Box::new(CueReplayAdvisor::OtlpSpanByKey(Rc::clone(
            findings,
        ))));
    }

    // Prepare the ingester
    let mut listener: Option<ListenerHandle> = None;
    let ingester = match (&input_source, &input_format) {
        (InputSource::File(path), InputFormat::Text) => TextFileIngester::new(path).ingest()?,

        (InputSource::Stdin, InputFormat::Text) => TextStdinIngester::new().ingest()?,

        (InputSource::File(path), InputFormat::Json) if args.cue_live_policy_file.is_some() => {
            let bytes = read_bounded_local(path, LOCAL_LIVE_SAMPLE_BYTES, "CUE live samples")?;
            let samples: Vec<Sample> = serde_json::from_slice(&bytes).map_err(cue_error)?;
            Box::new(samples.into_iter()) as Box<dyn Iterator<Item = Sample>>
        }

        (InputSource::File(path), InputFormat::Json) => JsonFileIngester::new(path).ingest()?,

        (InputSource::Stdin, InputFormat::Json) => JsonStdinIngester::new().ingest()?,

        (InputSource::Otlp, _) => {
            // With --output http the client owns the run: it stops it with
            // POST /stop and ends the process with POST /shutdown. A quiet
            // period must not end the run first.
            let inactivity_timeout = if is_http_output {
                if config.otlp.inactivity_timeout != 0 {
                    log_warn(
                        "--inactivity-timeout is ignored with --output http; \
                         the run stops on POST /stop",
                    );
                }
                0
            } else {
                config.otlp.inactivity_timeout
            };
            let otlp = OtlpIngester {
                otlp_grpc_address: config.otlp.grpc_address.clone(),
                otlp_grpc_port: config.otlp.grpc_port,
                otlp_http_port: config.otlp.http_port,
                admin_port: config.otlp.admin_port,
                inactivity_timeout,
                admission: if args.cue_otlp_spans {
                    OtlpAdmission::LoopbackScalarSpans
                } else if args.cue_otlp_cumulative_counter {
                    OtlpAdmission::LoopbackCumulativeCounter
                } else if args.cue_otlp_numeric_gauge {
                    OtlpAdmission::LoopbackNumericGauge
                } else if args.cue_otlp_integer_gauge {
                    OtlpAdmission::LoopbackIntegerGauge
                } else {
                    OtlpAdmission::All
                },
            };
            let (iter, handle) = otlp.ingest_otlp()?;
            listener = Some(handle);
            iter
        }
    };

    let mut occurrence_evidence = None;
    let ingester: Box<dyn Iterator<Item = Sample>> = if args.cue_invalid_metric_format_advice {
        let snapshot = cue_advice_snapshot
            .as_mut()
            .ok_or_else(|| cue_error("CUE metric replay requires a validated registry snapshot"))?;
        let (samples, advisor) = prepare_metric_replay(snapshot, ingester)?;
        live_checker.add_advisor(Box::new(advisor));
        Box::new(samples.into_iter())
    } else if cue_replay && !args.cue_otlp_spans && !args.has_cue_otlp_number_metric() {
        let mut samples = Vec::new();
        let mut has_events = false;
        for sample in ingester {
            let Sample::Span(span) = &sample else {
                return Err(cue_error(
                    "CUE replay supports only spans without events or links",
                ));
            };
            if !span.span_links.is_empty()
                || (!args.cue_namespace_shape_advice && !span.span_events.is_empty())
            {
                return Err(cue_error(
                    "CUE replay supports only spans without events or links",
                ));
            }
            if args.cue_namespace_shape_advice
                && span
                    .attributes
                    .iter()
                    .chain(span.span_events.iter().flat_map(|event| &event.attributes))
                    .any(non_scalar_attribute)
            {
                return Err(cue_error(
                    "CUE namespace shape advice requires scalar replay attributes",
                ));
            }
            if args.cue_live_policy_file.is_some()
                && (samples.len() >= 128
                    || span.attributes.len() > 32
                    || span.resource.is_some()
                    || span.instrumentation_scope.is_some()
                    || span.attributes.iter().any(non_scalar_attribute))
            {
                return Err(cue_error(
                    "CUE live policy accepts at most 128 context-free spans with at most 32 scalar attributes each",
                ));
            }
            has_events |= !span.span_events.is_empty();
            samples.push(sample);
        }
        if has_events {
            let evidence = SpanEventLookupEvidence {
                spans: samples
                    .iter()
                    .filter_map(|sample| match sample {
                        Sample::Span(span) => Some(key_only_span(span)),
                        _ => None,
                    })
                    .collect(),
                ..Default::default()
            };
            live_checker.add_advisor(Box::new(SpanEventLookupObserver(Rc::clone(
                &evidence.lookups,
            ))));
            occurrence_evidence = Some(evidence);
        }
        if let Some(snapshot) = cue_advice_snapshot.as_mut() {
            let keys: BTreeMap<&str, bool> = samples
                .iter()
                .filter_map(|sample| match sample {
                    Sample::Span(span) => Some(replay_attribute_keys(span)),
                    _ => None,
                })
                .flatten()
                .map(|key| (key, true))
                .collect();
            snapshot.attach_live_advice_keys(&keys)?;
            for (selected, projection) in [
                (args.cue_illegal_namespace_advice, "liveAdviceByAttribute"),
                (
                    args.cue_invalid_attribute_format_advice,
                    "liveAttributeFormatAdviceByAttribute",
                ),
            ] {
                if !selected {
                    continue;
                }
                let findings: BTreeMap<String, Vec<PolicyFinding>> = snapshot.export(projection)?;
                replay_key_coverage(&findings, &keys)?;
                live_checker.add_advisor(Box::new(CueReplayAdvisor::ByKey(findings)));
            }
            if args.cue_live_policy_file.is_some() {
                let findings = snapshot.export("organizationAdviceByAttribute")?;
                replay_key_coverage(&findings, &keys)?;
                live_checker.add_advisor(Box::new(CueReplayAdvisor::ByKey(findings)));
            }
            if args.cue_namespace_shape_advice {
                let findings = snapshot.export("liveNamespaceShapeAdviceByAttribute")?;
                replay_key_coverage(&findings, &keys)?;
                live_checker.add_advisor(Box::new(CueReplayAdvisor::NamespaceShape(findings)));
            }
        }
        Box::new(samples.into_iter())
    } else {
        ingester
    };

    // Create Tokio runtime if OTLP log emission is enabled
    // Use a multi-threaded runtime so we can use spawn_blocking
    let rt = if config.emit.otlp_logs {
        Some(
            tokio::runtime::Builder::new_multi_thread()
                .enable_all()
                .build()
                .map_err(|e| {
                    DiagnosticMessages::from(Error::OutputError {
                        error: format!("Failed to create Tokio runtime: {}", e),
                    })
                })?,
        )
    } else {
        None
    };

    // Enter the runtime context if OTLP emission is enabled
    // This is required for the batch exporter to spawn its background tasks
    let _guard = rt.as_ref().map(|rt| rt.enter());

    // Initialize OTLP emitter if requested
    // Must be done after entering the runtime
    if config.emit.otlp_logs {
        let emitter = if config.emit.otlp_logs_stdout {
            OtlpEmitter::new_stdout()
        } else {
            let endpoint = logs_endpoint(config.emit.otlp_logs_endpoint.as_deref(), |var| {
                std::env::var(var).ok()
            });
            // Checked before any sample is read, so a loop can never start.
            let own_listener = listener.as_ref().and_then(|handle| {
                handle
                    .addrs()
                    .iter()
                    .find(|addr| is_own_listener(&endpoint, **addr))
            });
            if let Some(addr) = own_listener {
                return Err(crate::registry::Error::EmitLoop {
                    endpoint,
                    listener: addr.to_string(),
                }
                .into());
            }
            log_info(format!("Emitting findings as OTLP logs to {endpoint}"));
            OtlpEmitter::new_grpc(&endpoint)?
        };
        live_checker.otlp_emitter = Some(Rc::new(emitter));
    }

    let report_mode = if is_http_output || output.is_file_output() {
        // HTTP output and file output force report mode
        true
    } else {
        // This flag is not set by default. The user can set it to disable streaming output
        // and force report mode.
        config.no_stream
    };

    let mut stats = if config.no_stats {
        LiveCheckStatistics::Disabled(DisabledStatistics::default())
    } else {
        LiveCheckStatistics::Cumulative(CumulativeStatistics::new(&live_checker.registry))
    };

    let mut samples = Vec::new();
    for (sample_index, mut sample) in ingester.enumerate() {
        if let (Some(findings), Sample::Span(span)) = (&otlp_advice, &sample) {
            let snapshot = cue_advice_snapshot
                .as_mut()
                .ok_or_else(|| cue_error("CUE OTLP advice requires a frozen registry"))?;
            let keys = replay_attribute_keys(span).map(|key| (key, true)).collect();
            *findings.borrow_mut() = cue_otlp_findings_for_keys(snapshot, &keys, args)?;
        }
        let parent = sample.clone();
        if occurrence_evidence.is_some() {
            let Sample::Span(span) = &mut sample else {
                return Err(cue_error("indexed CUE replay received a non-span sample"));
            };
            span.run_live_check_indexed(&mut live_checker, &mut stats, &parent, sample_index)?;
        } else {
            sample.run_live_check(&mut live_checker, &mut stats, None, &parent)?;
        }
        if report_mode || occurrence_evidence.is_some() {
            samples.push(sample);
        } else {
            // Output this sample immediately (streaming mode)
            output.generate(&sample).map_err(DiagnosticMessages::from)?;
        }
    }

    if let Some(evidence) = occurrence_evidence {
        let snapshot = cue_advice_snapshot
            .as_mut()
            .ok_or_else(|| cue_error("indexed CUE replay requires an advice snapshot"))?;
        snapshot.attach_span_event_lookups(&evidence.spans, &evidence.lookups.borrow())?;
        // The CUE contract rejects missing, extra, or key-mismatched lookups.
        // Do not emit any checked samples until it validates the whole batch.
        let _ = snapshot.export_raw("liveSpanEventKeyObservations", "json")?;
        if !report_mode {
            for sample in samples.drain(..) {
                output.generate(&sample).map_err(DiagnosticMessages::from)?;
            }
        }
    }

    stats.finalize(&live_checker);
    // A `None` threshold never fails.
    if let Some(threshold) = config.fail_on.as_finding_threshold() {
        if stats.should_fail(threshold) {
            exit_code = 1;
        }
    }

    if let (Some(threshold), Some(coverage)) =
        (config.coverage.fail_below, stats.registry_coverage())
    {
        if coverage < threshold {
            diag_msgs.extend_from_vec(vec![DiagnosticMessage::new(
                crate::registry::Error::CoverageBelowThreshold {
                    coverage,
                    threshold,
                    unseen: unseen_summary(&stats.unseen(live_checker.coverage_scope())),
                },
            )]);
        }
    }

    if is_http_output {
        let content_type = output.content_type().to_owned();
        let body = if output.is_line_oriented() {
            // For line-oriented formats (jsonl), build the body line by line
            let mut lines = Vec::new();
            for sample in &samples {
                lines.push(
                    output
                        .generate_to_string(sample)
                        .map_err(DiagnosticMessages::from)?,
                );
            }
            match &stats {
                LiveCheckStatistics::Cumulative(_) => {
                    lines.push(
                        output
                            .generate_to_string(&stats)
                            .map_err(DiagnosticMessages::from)?,
                    );
                }
                LiveCheckStatistics::Disabled(_) => {}
            }
            lines.join("\n")
        } else {
            let report = LiveCheckReport {
                samples,
                statistics: stats,
            };
            output
                .generate_to_string(&report)
                .map_err(DiagnosticMessages::from)?
        };
        // Serve the report at GET /report until POST /shutdown or a signal ends
        // the process. Reading it is the client's job.
        if let Some(handle) = listener.take() {
            handle.serve_report(Report {
                content_type,
                body: body.into(),
            });
        }
    } else if report_mode {
        generate_report(&mut output, samples, stats).map_err(DiagnosticMessages::from)?;
    } else {
        // Stats only (streaming mode finished)
        output.generate(&stats).map_err(DiagnosticMessages::from)?;
    }

    // The report is out. A waiting /stop returns and the listener ends.
    if let Some(handle) = listener {
        handle.finish();
    }

    for matcher in live_checker.matchers().iter() {
        if let Some((count, error)) = matcher.errors() {
            diag_msgs.extend_from_vec(vec![DiagnosticMessage::new(
                crate::registry::Error::MatcherFailedAtRuntime {
                    id: matcher.id.clone(),
                    count,
                    error: error.to_owned(),
                },
            )]);
        }
        if matcher.matched() == 0 {
            diag_msgs.extend_from_vec(vec![DiagnosticMessage::new(
                crate::registry::Error::MatcherNeverFired {
                    id: matcher.id.clone(),
                },
            )]);
        }
    }

    // Shutdown OTLP emitter to flush any pending log records
    if let Some(emitter) = live_checker.otlp_emitter {
        emitter.shutdown()?;
    }

    log_success(format!(
        "Performed live check for registry `{}`",
        registry_args.registry
    ));

    if diag_msgs.has_error() {
        return Err(diag_msgs);
    }

    Ok(ExitDirectives {
        exit_code,
        warnings: Some(diag_msgs),
    })
}

#[cfg(test)]
mod tests {
    #[cfg(feature = "legacy-jinja")]
    use serde_json::json;
    #[cfg(feature = "legacy-jinja")]
    use weaver_forge::config::Params;
    #[cfg(feature = "legacy-jinja")]
    use weaver_forge::{OutputProcessor, OutputTarget};
    #[cfg(feature = "legacy-jinja")]
    use weaver_live_check::{
        sample_attribute::SampleAttribute,
        sample_instrumentation_scope::SampleInstrumentationScope, LiveCheckResult, Sample,
    };

    #[cfg(feature = "legacy-jinja")]
    use super::DEFAULT_LIVE_CHECK_TEMPLATES;
    use super::{is_own_listener, logs_endpoint, RegistryLiveCheckArgs};
    use crate::registry::tests::assert_config_cli_consistency;

    #[test]
    fn config_fields_match_cli_args() {
        assert_config_cli_consistency::<RegistryLiveCheckArgs>();
    }

    #[cfg(feature = "legacy-jinja")]
    #[test]
    fn ansi_output_displays_instrumentation_scope_through_the_normal_sample_path() {
        let output = OutputProcessor::new(
            "ansi",
            "live_check",
            Some(&DEFAULT_LIVE_CHECK_TEMPLATES),
            None,
            OutputTarget::Stdout,
            Params::default(),
        )
        .expect("ANSI output processor should load");

        let sample = Sample::InstrumentationScope(SampleInstrumentationScope {
            name: "scope-name".to_owned(),
            version: Some("1.2.3".to_owned()),
            schema_url: Some("https://example.test/schema".to_owned()),
            attributes: vec![SampleAttribute {
                name: "scope.environment".to_owned(),
                value: Some(json!("test")),
                r#type: None,
                live_check_result: Some(LiveCheckResult::new()),
            }],
            dropped_attributes_count: 2,
            live_check_result: Some(LiveCheckResult::new()),
        });

        let rendered = output
            .generate_to_string(&sample)
            .expect("ANSI sample should render");

        assert_eq!(
            rendered.matches("Instrumentation scope").count(),
            1,
            "{rendered}"
        );
        assert!(
            rendered.contains("\x1b[92mscope-name\x1b[0m"),
            "scope name should use the finding-level sample header colour: {rendered}"
        );
        assert!(rendered.contains("1.2.3"), "{rendered}");
        assert!(
            rendered.contains("https://example.test/schema"),
            "{rendered}"
        );
        assert!(rendered.contains("scope.environment"), "{rendered}");
    }

    fn env_of<'a>(vars: &'a [(&'a str, &'a str)]) -> impl Fn(&str) -> Option<String> + 'a {
        |var| {
            vars.iter()
                .find(|(name, _)| *name == var)
                .map(|(_, value)| (*value).to_owned())
        }
    }

    #[test]
    fn the_logs_endpoint_follows_the_sdk_order() {
        let both = [
            ("OTEL_EXPORTER_OTLP_LOGS_ENDPOINT", "http://logs:4317"),
            ("OTEL_EXPORTER_OTLP_ENDPOINT", "http://all:4317"),
        ];
        assert_eq!(
            logs_endpoint(Some("http://flag:4317"), env_of(&both)),
            "http://flag:4317"
        );
        assert_eq!(logs_endpoint(None, env_of(&both)), "http://logs:4317");
        assert_eq!(logs_endpoint(None, env_of(&both[1..])), "http://all:4317");
        let empty = [("OTEL_EXPORTER_OTLP_LOGS_ENDPOINT", "")];
        assert_eq!(
            logs_endpoint(Some(""), env_of(&empty)),
            "http://localhost:4317"
        );
    }

    #[test]
    fn an_endpoint_on_the_listener_port_of_this_host_is_a_loop() {
        let loopback = "127.0.0.1:4317".parse().expect("valid address");
        for endpoint in [
            "http://localhost:4317",
            "http://LOCALHOST:4317",
            "http://127.0.0.1:4317",
            "http://127.0.0.2:4317",
            "http://[::1]:4317",
            "http://0.0.0.0:4317",
            "localhost:4317",
        ] {
            assert!(is_own_listener(endpoint, loopback), "{endpoint}");
        }
        let lan = "192.168.1.10:4317".parse().expect("valid address");
        assert!(is_own_listener("http://192.168.1.10:4317", lan));
        let http_default = "127.0.0.1:80".parse().expect("valid address");
        assert!(is_own_listener("http://localhost", http_default));
    }

    #[test]
    fn an_endpoint_elsewhere_is_not_a_loop() {
        let loopback = "127.0.0.1:4317".parse().expect("valid address");
        for endpoint in [
            "http://localhost:4318",
            "http://collector:4317",
            "http://192.168.1.10:4317",
            "http://localhost",
            "not a uri",
        ] {
            assert!(!is_own_listener(endpoint, loopback), "{endpoint}");
        }
        // A listener on every address is only reached through this host.
        let any = "0.0.0.0:4317".parse().expect("valid address");
        assert!(is_own_listener("http://localhost:4317", any));
        assert!(!is_own_listener("http://collector:4317", any));
    }

    #[cfg(feature = "legacy-rego")]
    #[test]
    fn policy_timeout_reaches_live_check_rego_advisor() {
        use clap::Parser;

        let dir = tempfile::tempdir().expect("temp dir");
        let policy = dir.path().join("slow_advice.rego");
        std::fs::write(
            &policy,
            r#"
package live_check_advice
import rego.v1

deny contains finding if {
    heavy := [x | some i in numbers.range(1, 200); some j in numbers.range(1, 200); x := i + j]
    count(heavy) == 0
    finding := {"type": "advice", "advice_type": "slow", "advice_level": "violation", "message": "unreachable"}
}
"#,
        )
        .expect("write slow advice policy");

        let input = dir.path().join("samples.json");
        std::fs::write(
            &input,
            r#"[{"attribute": {"name": "test.attr", "value": "v"}}]"#,
        )
        .expect("write samples");

        let model = dir.path().join("model");
        std::fs::create_dir_all(&model).expect("create model dir");
        std::fs::write(
            model.join("registry.yaml"),
            r#"
groups:
  - id: registry.example
    type: attribute_group
    brief: Example attributes.
    attributes:
      - id: test.attr
        type: string
        brief: Example attribute.
        stability: stable
        examples: [v]
"#,
        )
        .expect("write registry");

        let cli_bounded = crate::cli::Cli::try_parse_from([
            "weaver",
            "registry",
            "live-check",
            "-r",
            model.to_str().unwrap(),
            "--skip-policies",
            "--advice-policies",
            policy.to_str().unwrap(),
            "--input-source",
            input.to_str().unwrap(),
            "--input-format",
            "json",
            "--output",
            "none",
            "--policy-timeout",
            "1ns",
        ])
        .expect("parse bounded live-check");
        assert_eq!(crate::run_command(&cli_bounded).exit_code, 1);

        let cli_unlimited = crate::cli::Cli::try_parse_from([
            "weaver",
            "registry",
            "live-check",
            "-r",
            model.to_str().unwrap(),
            "--skip-policies",
            "--advice-policies",
            policy.to_str().unwrap(),
            "--input-source",
            input.to_str().unwrap(),
            "--input-format",
            "json",
            "--output",
            "none",
            "--policy-timeout",
            "unlimited",
        ])
        .expect("parse unlimited live-check");
        assert_eq!(crate::run_command(&cli_unlimited).exit_code, 0);
    }

    #[cfg(not(feature = "legacy-rego"))]
    #[test]
    fn live_check_without_rego_refuses_legacy_advice_even_with_registry_policy_skip() {
        use crate::cli::{Cli, Commands};
        use crate::registry::{RegistryCommand, RegistrySubCommand};
        use clap::Parser;
        use weaver_common::vdir::VirtualDirectoryLoader;

        let cli = Cli::try_parse_from([
            "weaver",
            "registry",
            "live-check",
            "-r",
            "/path/does/not/exist",
            "--skip-policies",
            "--input-source",
            "/input/does/not/exist",
            "--input-format",
            "json",
            "--output",
            "none",
        ])
        .expect("parse legacy live check");
        let Some(Commands::Registry(RegistryCommand {
            command: RegistrySubCommand::LiveCheck(args),
        })) = cli.command
        else {
            panic!("expected live-check command");
        };
        let diag = super::command(&args, None, &VirtualDirectoryLoader::new())
            .err()
            .expect("legacy advice should fail before opening these paths");
        let rendered = format!("{diag:?}");
        assert!(
            rendered.contains("Legacy live-check advice requires the legacy-rego"),
            "{rendered}"
        );
        assert!(
            rendered.contains("--skip-policies only skips registry policy evaluation"),
            "{rendered}"
        );
    }
}
