//! Weaver CLI tool.

#![allow(clippy::print_stdout)]

use std::path::PathBuf;

use clap::CommandFactory;
use clap::{Args, Parser};
use clap_complete::{generate, Shell};
use log::info;
use std::io;
use std::io::Write;

use registry::{resolve_weaver_config, semconv_registry};
use weaver_common::diagnostic::{enable_future_mode, DiagnosticMessages};
use weaver_common::log_error;
#[cfg(feature = "legacy-jinja")]
use weaver_forge::config::Params;
use weaver_forge::{OutputProcessor, OutputTarget};

use crate::cli::{Cli, Commands};
#[cfg(feature = "legacy-jinja")]
use crate::diagnostic::DEFAULT_DIAGNOSTIC_TEMPLATES;

mod cli;
mod crypto;
mod diagnostic;
#[cfg(all(
    any(
        test,
        all(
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
            target_env = "gnu"
        )
    ),
    target_os = "linux",
    target_arch = "x86_64"
))]
mod paired_cue_identity;
#[cfg(all(
    feature = "paired-local-v2-stats",
    target_os = "linux",
    target_arch = "x86_64",
    target_env = "gnu"
))]
mod paired_local_stats;
#[cfg(all(
    feature = "paired-local-v2-stats-native-only",
    not(any(
        feature = "legacy-jinja",
        feature = "legacy-jq",
        feature = "legacy-rego"
    )),
    target_os = "linux",
    target_arch = "x86_64",
    target_env = "gnu"
))]
mod paired_local_stats_native;
mod registry;
mod serve;
mod weaver;

/// Set of parameters used to specify the diagnostic format.
///
/// All fields are `Option` so we can distinguish "user set this on the CLI"
/// from "use the default". Resolution happens via [`DiagnosticArgs::to_effective`].
#[derive(Args, Debug, Clone, Default)]
pub(crate) struct DiagnosticArgs {
    /// Format used to render the diagnostic messages. Predefined formats are: ansi, json,
    /// gh_workflow_command. [default: ansi]
    #[arg(long)]
    pub(crate) diagnostic_format: Option<String>,

    /// Path to the directory where the diagnostic templates are located.
    /// [default: diagnostic_templates]
    #[arg(long)]
    pub(crate) diagnostic_template: Option<PathBuf>,

    /// Send the output to stdout instead of stderr. [default: false]
    #[arg(long, num_args = 0..=1, default_missing_value = "true")]
    pub(crate) diagnostic_stdout: Option<bool>,
}

impl DiagnosticArgs {
    /// Field names to list in `excluded_args()` for any command that
    /// flattens `DiagnosticArgs`.
    pub(crate) const EXCLUDED_ARGS: &[&str] = &[
        "diagnostic_format",
        "diagnostic_template",
        "diagnostic_stdout",
    ];

    /// Apply CLI overrides (layer 3) onto an effective diagnostic config.
    pub(crate) fn apply_to(&self, effective: &mut weaver_config::EffectiveDiagnosticConfig) {
        if let Some(format) = &self.diagnostic_format {
            effective.diagnostic_format.clone_from(format);
        }
        if let Some(template) = &self.diagnostic_template {
            effective.diagnostic_template.clone_from(template);
        }
        if let Some(v) = self.diagnostic_stdout {
            effective.diagnostic_stdout = v;
        }
    }

    /// Build an effective diagnostic config: defaults → config → CLI.
    pub(crate) fn to_effective(
        &self,
        cfg: Option<&weaver_config::WeaverConfig>,
    ) -> weaver_config::EffectiveDiagnosticConfig {
        let mut effective = weaver_config::EffectiveDiagnosticConfig::default();
        if let Some(wc) = cfg {
            effective.layer_config(&wc.diagnostics);
        }
        self.apply_to(&mut effective);
        effective
    }
}

/// Result of a command execution.
#[derive(Debug)]
pub(crate) struct CmdResult {
    pub(crate) command_result: Result<ExitDirectives, DiagnosticMessages>,
    pub(crate) diagnostics: weaver_config::EffectiveDiagnosticConfig,
}

/// Exit directives.
#[derive(Debug, Clone)]
pub(crate) struct ExitDirectives {
    /// Exit code.
    exit_code: i32,
    /// Non-error diagnostic messages to log out.
    warnings: Option<DiagnosticMessages>,
}

impl CmdResult {
    /// Create a new command result.
    pub(crate) fn new(
        command_result: Result<ExitDirectives, DiagnosticMessages>,
        diagnostics: weaver_config::EffectiveDiagnosticConfig,
    ) -> Self {
        Self {
            command_result,
            diagnostics,
        }
    }
}

fn main() -> Result<(), String> {
    #[cfg(all(
        feature = "paired-local-v2-stats-native-only",
        not(any(
            feature = "legacy-jinja",
            feature = "legacy-jq",
            feature = "legacy-rego"
        )),
        target_os = "linux",
        target_arch = "x86_64",
        target_env = "gnu"
    ))]
    if paired_local_stats_native::ENABLED {
        return run_native_local_stats();
    }

    #[cfg(all(
        feature = "paired-local-v2-stats",
        target_os = "linux",
        target_arch = "x86_64",
        target_env = "gnu"
    ))]
    if paired_local_stats::capability_probe() {
        return Ok(());
    }
    // Reusable crates deliberately leave Rustls's process-wide crypto provider
    // unspecified. The CLI owns that decision, so install the provider selected
    // by its crypto-* feature before any HTTP or Git client can initialize.
    crypto::install_crypto_provider()?;

    let cli = Cli::parse();

    let start = std::time::Instant::now();

    if !cli.quiet {
        // Initialize the logger
        let level = if cli.debug == 1 {
            log::LevelFilter::Debug
        } else if cli.debug >= 2 {
            log::LevelFilter::Trace
        } else {
            log::LevelFilter::Info
        };
        env_logger::builder()
            .filter(None, level)
            .format(|buf, record| writeln!(buf, "{}", record.args()))
            .init();

        log::debug!("Debug is set to {}", cli.debug);
    }

    // Force the `miette` context to 5 lines.
    miette::set_hook(Box::new(|_| {
        Box::new(
            miette::MietteHandlerOpts::new()
                .terminal_links(true)
                .context_lines(5)
                .build(),
        )
    }))
    .expect("Failed to set miette hook");

    let exit_directives = run_command(&cli);

    let elapsed = start.elapsed();
    info!("\nTotal execution time: {:?}s", elapsed.as_secs_f64());

    // Exit the process with the exit code provided by the `run_command` function.
    #[allow(clippy::exit)]
    std::process::exit(exit_directives.exit_code);
}

#[cfg(all(
    feature = "paired-local-v2-stats-native-only",
    not(any(
        feature = "legacy-jinja",
        feature = "legacy-jq",
        feature = "legacy-rego"
    )),
    target_os = "linux",
    target_arch = "x86_64",
    target_env = "gnu"
))]
#[allow(clippy::exit, clippy::print_stderr)]
fn run_native_local_stats() -> Result<(), String> {
    use paired_local_stats_native::{request, Request};
    let installed = std::env::current_exe().map_err(|error| error.to_string())?;
    match request(&installed, std::env::args_os().skip(1)) {
        Ok(Request::Probe) => paired_cue_identity::print_probe(paired_local_stats_native::CONTRACT),
        Ok(Request::Stats(path)) => {
            let result = (|| {
                let cwd = std::env::current_dir().map_err(registry::cue::cue_error)?;
                paired_local_stats_native::reject_ambient(&cwd)
                    .map_err(registry::cue::cue_error)?;
                registry::run_native_local_stats(&path, &installed)
            })();
            if let Err(diagnostics) = result {
                // The restricted artifact has no configurable diagnostic renderer or
                // fallback dispatch. Native diagnostics always stay on stderr.
                if let Err(error) = print_bundled_json_diagnostics(false, &diagnostics) {
                    eprintln!("native stats: failed to render diagnostics: {error}");
                }
                std::process::exit(1);
            }
        }
        Err(error) => {
            eprintln!("native stats: {error}");
            std::process::exit(64);
        }
    }
    Ok(())
}

/// Run the command specified by the CLI arguments and return the exit directives.
fn run_command(cli: &Cli) -> ExitDirectives {
    if cli.future {
        enable_future_mode();
    }
    if cli.allow_git_credentials {
        weaver_common::vdir::enable_git_credentials();
    }
    // Load `.weaver.toml` (global `--config` overrides cwd discovery) and
    // build the HTTP auth resolver once for the whole invocation.
    let weaver_config = match resolve_weaver_config(cli.config.as_deref()) {
        Ok(wc) => wc,
        Err(diag) => {
            return process_diagnostics(CmdResult::new(
                Err(diag),
                DiagnosticArgs::default().to_effective(None),
            ));
        }
    };
    let cfg = weaver_config.as_ref();
    if let Err(error) = diagnostic::preflight::validate(cli, cfg, weaver_forge::JINJA_AVAILABLE) {
        // An unavailable renderer must stop before any command effects.
        diagnostic::preflight::report(&error);
        return ExitDirectives {
            exit_code: 1,
            warnings: None,
        };
    }
    let vdir_loader = resolve_vdir_loader(cli, cfg);
    let cmd_result = match &cli.command {
        Some(Commands::Registry(params)) => {
            semconv_registry(params, cfg, &vdir_loader, cli.quiet && cli.debug == 0)
        }
        Some(Commands::Diagnostic(params)) => diagnostic::diagnostic(params),
        Some(Commands::Serve(params)) => serve::command(params, cfg, &vdir_loader),
        Some(Commands::Completion(completions)) => {
            if let Err(e) = generate_completion(&completions.shell, &completions.completion_file) {
                log_error(&e);
                return ExitDirectives {
                    exit_code: 1,
                    warnings: None,
                };
            }
            return ExitDirectives {
                exit_code: 0,
                warnings: None,
            };
        }
        Some(Commands::MarkdownHelp) => {
            // Generate: cargo run -- --quiet markdown-help > docs/usage.md
            clap_markdown::print_help_markdown::<Cli>();
            return ExitDirectives {
                exit_code: 0,
                warnings: None,
            };
        }
        None => {
            return ExitDirectives {
                exit_code: 0,
                warnings: None,
            }
        }
    };

    process_diagnostics(cmd_result)
}

/// Match the bundled JSON template's public output without invoking Jinja or jaq.
#[allow(clippy::print_stderr)]
fn print_bundled_json_diagnostics(
    stdout: bool,
    messages: &DiagnosticMessages,
) -> Result<(), weaver_forge::error::Error> {
    let serialization_error =
        |error: serde_json::Error| weaver_forge::error::Error::SerializationError {
            error: error.to_string(),
        };
    let mut messages = serde_json::to_value(messages).map_err(serialization_error)?;
    messages.sort_all_objects();
    let json = serde_json::to_string_pretty(&messages).map_err(serialization_error)?;
    // Preserve the old tojson filter's HTML-safe spelling in exact JSON output.
    let mut content = String::with_capacity(json.len());
    for ch in json.chars() {
        match ch {
            '<' => content.push_str(r"\u003c"),
            '>' => content.push_str(r"\u003e"),
            '&' => content.push_str(r"\u0026"),
            '\'' => content.push_str(r"\u0027"),
            _ => content.push(ch),
        }
    }
    if stdout {
        println!("{content}");
    } else {
        eprintln!("{content}");
    }
    Ok(())
}

/// View of the existing structured diagnostic consumed by the bundled ANSI renderer.
/// Both renderers receive the same diagnostic and do not recompute severity.
#[derive(serde::Deserialize)]
struct AnsiDiagnosticRow {
    diagnostic: AnsiDiagnosticMessage,
    error: serde_json::Value,
}

#[derive(serde::Deserialize)]
struct AnsiDiagnosticMessage {
    ansi_message: String,
}

#[derive(serde::Deserialize)]
struct GithubPolicyError {
    provenance: String,
    violation: GithubPolicyFinding,
}

#[derive(serde::Deserialize)]
struct GithubPolicyFinding {
    id: String,
    message: String,
}

/// Preserve the legacy workflow-command projection, including its empty
/// ordinary group and the repeated policy text for mixed reports. Use the
/// bundled JSON format for complete diagnostic records.
#[allow(clippy::print_stderr)]
fn print_bundled_github_diagnostics(
    stdout: bool,
    messages: &DiagnosticMessages,
) -> Result<(), weaver_forge::error::Error> {
    use std::fmt::Write as _;

    let serialization_error =
        |error: serde_json::Error| weaver_forge::error::Error::SerializationError {
            error: error.to_string(),
        };
    let rows: Vec<AnsiDiagnosticRow> =
        serde_json::from_value(serde_json::to_value(messages).map_err(serialization_error)?)
            .map_err(serialization_error)?;
    let mut policy_messages = Vec::new();
    let mut output = String::new();
    let mut has_other_diagnostics = false;
    for row in rows {
        if row.error.get("type").and_then(serde_json::Value::as_str) != Some("policy_violation") {
            has_other_diagnostics = true;
            continue;
        }
        let policy: GithubPolicyError =
            serde_json::from_value(row.error).map_err(serialization_error)?;
        if policy_messages.is_empty() {
            output.push_str("\n::group::Policy violation report\n");
        }
        writeln!(
            output,
            "::error file={}, title={}::message={}",
            policy.provenance, policy.violation.id, policy.violation.message
        )
        .expect("writing to a String cannot fail");
        policy_messages.push(row.diagnostic.ansi_message);
    }
    if !policy_messages.is_empty() {
        output.push_str("::endgroup::\n");
    }
    if has_other_diagnostics {
        output.push_str("\n::group::Diagnostic report\n");
        for message in policy_messages {
            writeln!(output, "\n{message}").expect("writing to a String cannot fail");
        }
        output.push_str("\n::endgroup::\n");
    }
    if stdout {
        println!("{output}");
    } else {
        eprintln!("{output}");
    }
    Ok(())
}

#[derive(serde::Deserialize)]
struct AnsiPolicyError {
    provenance: String,
    violation: AnsiPolicyFinding,
}

#[derive(serde::Deserialize)]
struct AnsiPolicyFinding {
    id: String,
    level: String,
    message: String,
    context: Option<std::collections::BTreeMap<String, serde_json::Value>>,
}

/// Diagnostic values use the stock display convention: bare scalar strings at
/// the context level, quoted strings inside structured values, and `none` for
/// JSON null. This does not affect the machine-readable JSON output.
struct AnsiContextValue<'a>(&'a serde_json::Value);

impl std::fmt::Debug for AnsiContextValue<'_> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        use serde_json::Value;
        match self.0 {
            Value::Null => f.write_str("none"),
            Value::Bool(value) => std::fmt::Debug::fmt(value, f),
            Value::Number(value) => {
                if let Some(value) = value.as_i64() {
                    std::fmt::Debug::fmt(&value, f)
                } else if let Some(value) = value.as_u64() {
                    std::fmt::Debug::fmt(&value, f)
                } else if let Some(value) = value.as_f64() {
                    std::fmt::Debug::fmt(&value, f)
                } else {
                    std::fmt::Display::fmt(value, f)
                }
            }
            Value::String(value) => std::fmt::Debug::fmt(value, f),
            Value::Array(items) => f
                .debug_list()
                .entries(items.iter().map(AnsiContextValue))
                .finish(),
            Value::Object(items) => {
                // Sort explicitly, independent of serde_json's map features.
                let ordered = items.iter().collect::<std::collections::BTreeMap<_, _>>();
                f.debug_map()
                    .entries(
                        ordered
                            .into_iter()
                            .map(|(key, value)| (key, AnsiContextValue(value))),
                    )
                    .finish()
            }
        }
    }
}

impl std::fmt::Display for AnsiContextValue<'_> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self.0 {
            serde_json::Value::String(value) => f.write_str(value),
            serde_json::Value::Number(value) if value.is_f64() => {
                let number = value.as_f64().expect("JSON float").to_string();
                f.write_str(&number)?;
                if !number.contains('.') {
                    f.write_str(".0")?;
                }
                Ok(())
            }
            _ => std::fmt::Debug::fmt(self, f),
        }
    }
}

/// Render plain diagnostics and policy findings with object-valued contexts.
/// Non-object policy contexts retain the legacy formatter's behavior, or
/// preserve all evidence as bundled JSON when that formatter is absent.
#[allow(clippy::print_stderr)]
fn print_bundled_ansi_diagnostics(
    stdout: bool,
    messages: &DiagnosticMessages,
) -> Result<bool, weaver_forge::error::Error> {
    use std::fmt::Write as _;

    let serialization_error =
        |error: serde_json::Error| weaver_forge::error::Error::SerializationError {
            error: error.to_string(),
        };
    let value = serde_json::to_value(messages).map_err(serialization_error)?;
    let rows: Vec<AnsiDiagnosticRow> =
        serde_json::from_value(value).map_err(serialization_error)?;
    let mut output = String::from("\n\x1b[31m\x1b[1mDiagnostic report\x1b[0m\x1b[0m:\n");
    for row in rows {
        output.push('\n');
        if row.error.get("type").and_then(serde_json::Value::as_str) != Some("policy_violation") {
            output.push_str(&row.diagnostic.ansi_message);
            output.push('\n');
            continue;
        }
        let Ok(policy) = serde_json::from_value::<AnsiPolicyError>(row.error) else {
            // Nothing has been written to either stream yet.
            return Ok(false);
        };
        let finding = policy.violation;
        let cyan = |text: &str| format!("\x1b[36m{text}\x1b[0m");
        writeln!(
            output,
            "Violation: \x1b[32m\x1b[1m{}\x1b[0m\x1b[0m\n  - Message   : {}\n  - Level     : {}",
            finding.id,
            cyan(&finding.message),
            cyan(&finding.level),
        )
        .expect("writing to a String cannot fail");
        output.push_str("  - Context   : ");
        if let Some(context) = finding.context {
            for (key, value) in context {
                write!(
                    output,
                    "\n    - {key} : {}",
                    cyan(&AnsiContextValue(&value).to_string())
                )
                .expect("writing to a String cannot fail");
            }
        }
        writeln!(output, "\n  - Provenance: {}", cyan(&policy.provenance))
            .expect("writing to a String cannot fail");
    }
    if stdout {
        println!("{output}");
    } else {
        eprintln!("{output}");
    }
    Ok(true)
}

fn print_diagnostics(
    diagnostics: &weaver_config::EffectiveDiagnosticConfig,
    diagnostic_messages: &DiagnosticMessages,
) -> Result<(), weaver_forge::error::Error> {
    // The embedded template only matches the exact lowercase directory name.
    // Preserve custom override priority and other spellings' fallback behavior.
    if diagnostics.diagnostic_format == "json"
        && !diagnostics.diagnostic_template.join("json").exists()
    {
        return print_bundled_json_diagnostics(diagnostics.diagnostic_stdout, diagnostic_messages);
    }
    if diagnostics.diagnostic_format == "ansi"
        && !diagnostics.diagnostic_template.join("ansi").exists()
        && print_bundled_ansi_diagnostics(diagnostics.diagnostic_stdout, diagnostic_messages)?
    {
        return Ok(());
    }
    if diagnostics.diagnostic_format == "gh_workflow_command"
        && !diagnostics
            .diagnostic_template
            .join("gh_workflow_command")
            .exists()
    {
        return print_bundled_github_diagnostics(
            diagnostics.diagnostic_stdout,
            diagnostic_messages,
        );
    }
    #[cfg(not(feature = "legacy-jinja"))]
    {
        if diagnostics.diagnostic_format != "json"
            && diagnostics.diagnostic_format.eq_ignore_ascii_case("json")
        {
            // Exact lowercase json is a bundled template in stock. Other
            // spellings use the generic formatter after exact-target preflight.
            let target = if diagnostics.diagnostic_stdout {
                OutputTarget::Stdout
            } else {
                OutputTarget::Stderr
            };
            let mut output =
                OutputProcessor::new_builtin(&diagnostics.diagnostic_format, "errors", target)?;
            return output.generate(diagnostic_messages);
        }
        // ANSI's scoped renderer declines non-object policy contexts. Keep
        // all structured evidence using the bundled JSON serializer instead.
        print_bundled_json_diagnostics(diagnostics.diagnostic_stdout, diagnostic_messages)
    }
    #[cfg(feature = "legacy-jinja")]
    {
        let target = if diagnostics.diagnostic_stdout {
            OutputTarget::Stdout
        } else {
            OutputTarget::Stderr
        };
        let mut output = OutputProcessor::new(
            &diagnostics.diagnostic_format,
            "errors",
            Some(&DEFAULT_DIAGNOSTIC_TEMPLATES),
            Some(diagnostics.diagnostic_template.clone()),
            target,
            Params::default(),
        )?;
        output.generate(diagnostic_messages)
    }
}

/// Render the diagnostic messages based on the diagnostic configuration and return the exit
/// directives based on the diagnostic messages and the CmdResult quiet mode.
fn process_diagnostics(cmd_result: CmdResult) -> ExitDirectives {
    #[cfg(not(feature = "paired-local-v2-stats-native-only"))]
    if cmd_result.diagnostics.diagnostic_format == diagnostic::packages_compact::FORMAT {
        return diagnostic::packages_compact::process(cmd_result);
    }
    let diagnostics = &cmd_result.diagnostics;
    let mut exit_directives = if let Ok(exit_directives) = &cmd_result.command_result {
        exit_directives.clone()
    } else {
        ExitDirectives {
            exit_code: 0,
            warnings: None,
        }
    };

    if let Err(diagnostic_messages) = cmd_result.command_result {
        match print_diagnostics(diagnostics, &diagnostic_messages) {
            Ok(_) => {}
            Err(e) => {
                log_error(format!(
                    "Failed to render the diagnostic messages. Error: {e}"
                ));
                exit_directives.exit_code = 1;
                return exit_directives;
            }
        }
        if diagnostic_messages.has_error() {
            exit_directives.exit_code = 1;
        }
    } else if let Some(ref warnings) = exit_directives.warnings {
        if !warnings.is_empty() {
            match print_diagnostics(diagnostics, warnings) {
                Ok(_) => {}
                Err(e) => {
                    log_error(format!(
                        "Failed to render the diagnostic messages. Error: {e}"
                    ));
                }
            }
        }
    }

    exit_directives
}

fn resolve_vdir_loader(
    cli: &Cli,
    cfg: Option<&weaver_config::WeaverConfig>,
) -> weaver_common::vdir::VirtualDirectoryLoader {
    weaver_common::vdir::VirtualDirectoryLoader::new()
        .with_auth(registry::auth_resolver_from_config(cfg))
        .with_limits(resolve_vdir_limits(cli, cfg))
}

fn resolve_vdir_limits(
    cli: &Cli,
    cfg: Option<&weaver_config::WeaverConfig>,
) -> weaver_common::vdir::VdirLimits {
    let mut limits = weaver_common::vdir::VdirLimits::default();
    if let Some(wc) = cfg {
        if let Some(max_size) = wc.vdir.max_size {
            limits.max_size_bytes = max_size.as_bytes();
        }
        if let Some(max_files) = wc.vdir.max_archive_files {
            limits.max_archive_files = max_files.as_count();
        }
    }
    if let Some(max_size) = cli.vdir_max_size {
        limits.max_size_bytes = max_size.as_bytes();
    }
    if let Some(max_files) = cli.vdir_max_archive_files {
        limits.max_archive_files = max_files.as_count();
    }
    limits
}

fn generate_completion(shell: &Shell, output_file: &Option<PathBuf>) -> Result<(), String> {
    let mut app = Cli::command();
    let bin_name = app.get_name().to_owned();

    if let Some(file_path) = output_file {
        let file = std::fs::File::create(file_path)
            .map_err(|e| format!("Failed to create file '{}': {}", file_path.display(), e))?;
        generate(*shell, &mut app, bin_name, &mut io::BufWriter::new(file));
    } else {
        // Default to writing to STDOUT
        generate(*shell, &mut app, bin_name, &mut io::stdout());
    }

    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use clap::Parser;
    use weaver_common::vdir::{DEFAULT_MAX_ARCHIVE_FILES, DEFAULT_MAX_VDIR_SIZE_BYTES};

    #[test]
    fn test_cli_parses_vdir_limits_and_layers_over_config() {
        let cli_default = Cli::try_parse_from(["weaver", "registry", "check"]).unwrap();
        assert_eq!(cli_default.vdir_max_size, None);
        assert_eq!(cli_default.vdir_max_archive_files, None);

        let limits = resolve_vdir_limits(&cli_default, None);
        assert_eq!(limits.max_size_bytes, Some(DEFAULT_MAX_VDIR_SIZE_BYTES));
        assert_eq!(limits.max_archive_files, Some(DEFAULT_MAX_ARCHIVE_FILES));

        let mut cfg = weaver_config::WeaverConfig::default();
        cfg.vdir.max_size = Some("1GiB".parse().unwrap());
        cfg.vdir.max_archive_files = Some("unlimited".parse().unwrap());
        let layered = resolve_vdir_limits(&cli_default, Some(&cfg));
        assert_eq!(layered.max_size_bytes, Some(1024 * 1024 * 1024));
        assert_eq!(layered.max_archive_files, None);

        let cli_override = Cli::try_parse_from([
            "weaver",
            "--vdir-max-size",
            "unlimited",
            "--vdir-max-archive-files",
            "123",
            "registry",
            "check",
        ])
        .unwrap();
        let overridden = resolve_vdir_limits(&cli_override, Some(&cfg));
        assert_eq!(overridden.max_size_bytes, None);
        assert_eq!(overridden.max_archive_files, Some(123));

        let loader = resolve_vdir_loader(&cli_override, Some(&cfg));
        assert_eq!(loader.limits(), overridden);
    }

    #[cfg(not(feature = "legacy-jinja"))]
    #[test]
    fn unavailable_diagnostic_renderer_refuses_package_before_create_or_clobber() {
        use clap::Parser;

        let dir = tempfile::tempdir().expect("tempdir");
        let output = dir.path().join("out");
        let config = dir.path().join("weaver.toml");
        std::fs::write(&config, "").expect("write empty config");
        let package = |format| {
            let cli = Cli::try_parse_from([
                "weaver",
                "--quiet",
                "--config",
                config.to_str().unwrap(),
                "registry",
                "package",
                "--v2",
                "--skip-policies",
                "-r",
                "tests/package/valid_registry",
                "--resolved-registry-uri",
                "https://test/semconv/1.0.0/resolved.yaml",
                "--diagnostic-format",
                format,
                "--output",
                output.to_str().unwrap(),
            ])
            .expect("parse package command");
            run_command(&cli).exit_code
        };

        assert_eq!(package("unsupported-template"), 1);
        assert!(!output.exists());
        assert_eq!(package("json"), 0);
        assert!(output.join("manifest.yaml").is_file());
        std::fs::write(output.join("resolved.yaml"), b"previous contents")
            .expect("write previous output");
        assert_eq!(package("unsupported-template"), 1);
        assert_eq!(
            std::fs::read(output.join("resolved.yaml")).expect("read previous output"),
            b"previous contents"
        );
    }
}
