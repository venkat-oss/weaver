//! Preserve command effect boundaries for diagnostic rendering.

use super::DiagnosticSubCommand;
use crate::cli::{Cli, Commands};
#[cfg(not(feature = "paired-local-v2-stats-native-only"))]
use crate::registry::RegistrySubCommand;
use crate::DiagnosticArgs;
use std::io::ErrorKind;
use std::path::Path;
use weaver_config::WeaverConfig;

pub(crate) fn validate(
    cli: &Cli,
    cfg: Option<&WeaverConfig>,
    legacy_jinja: bool,
) -> Result<(), String> {
    let (args, cfg): (&DiagnosticArgs, _) = match &cli.command {
        Some(Commands::Registry(registry)) => (registry.command.diagnostic_args(), cfg),
        Some(Commands::Serve(serve)) => (&serve.diagnostic, cfg),
        Some(Commands::Diagnostic(diagnostic)) => match &diagnostic.command {
            DiagnosticSubCommand::Init(args) => (&args.diagnostic, None),
        },
        Some(Commands::Completion(_) | Commands::MarkdownHelp) | None => return Ok(()),
    };
    let diagnostic = args.to_effective(cfg);
    let format = &diagnostic.diagnostic_format;
    #[cfg(not(feature = "paired-local-v2-stats-native-only"))]
    if format == super::packages_compact::FORMAT {
        let Some(Commands::Registry(registry)) = &cli.command else {
            return Err("Fixed CUE diagnostics require read-only registry check.".to_owned());
        };
        let RegistrySubCommand::Check(check) = &registry.command else {
            return Err("Fixed CUE diagnostics require read-only registry check.".to_owned());
        };
        if args.diagnostic_format.as_deref() != Some(super::packages_compact::FORMAT)
            || !cli.quiet
            || cli.debug != 0
            || cli.future
            || cli.allow_git_credentials
            || !check.admits_fixed_diagnostics(cfg)
        {
            return Err("Fixed CUE diagnostics require explicit quiet local V2 registry check without alternate inputs or coverage output.".to_owned());
        }
        if args.diagnostic_template.is_some()
            || cfg.is_some_and(|c| c.diagnostics.template.is_some())
        {
            return Err("Fixed CUE diagnostics do not accept a template override.".to_owned());
        }
        return reject_override(&diagnostic.diagnostic_template.join(format), |path| {
            format!(
                "Fixed CUE diagnostics do not accept a template override at {}.",
                path.display()
            )
        });
    }
    if legacy_jinja {
        return Ok(());
    }
    if !matches!(format.as_str(), "ansi" | "gh_workflow_command")
        && !format.eq_ignore_ascii_case("json")
    {
        return Err(format!(
            "Diagnostic format {format:?} is unavailable without legacy-jinja support; use ansi, json, or gh_workflow_command."
        ));
    }
    reject_override(&diagnostic.diagnostic_template.join(format), |path| {
        format!(
            "Diagnostic template override at {} is unavailable without legacy-jinja support.",
            path.display()
        )
    })
}

fn reject_override(
    path: &Path,
    error_for_path: impl FnOnce(&Path) -> String,
) -> Result<(), String> {
    match path.symlink_metadata() {
        Err(error) if error.kind() == ErrorKind::NotFound => Ok(()),
        Err(error) => Err(format!(
            "Cannot check for a diagnostic template override at {}: {error}",
            path.display()
        )),
        Ok(_) => Err(error_for_path(path)),
    }
}

#[allow(clippy::print_stderr)]
pub(crate) fn report(error: &str) {
    eprintln!("{error}");
}
