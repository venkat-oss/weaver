//! Preserve effect boundaries when the compiled CLI has no template renderer.

use super::DiagnosticSubCommand;
use crate::cli::{Cli, Commands};
use crate::DiagnosticArgs;
use std::io::ErrorKind;
use weaver_config::WeaverConfig;

pub(crate) fn validate(cli: &Cli, cfg: Option<&WeaverConfig>) -> Result<(), String> {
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
    if !matches!(format.as_str(), "ansi" | "gh_workflow_command")
        && !format.eq_ignore_ascii_case("json")
    {
        return Err(format!(
            "Diagnostic format {format:?} is unavailable without legacy-jinja support; use ansi, json, or gh_workflow_command."
        ));
    }
    let path = diagnostic.diagnostic_template.join(format);
    match path.symlink_metadata() {
        Err(error) if error.kind() == ErrorKind::NotFound => Ok(()),
        Err(error) => Err(format!(
            "Cannot check for a diagnostic template override at {}: {error}",
            path.display()
        )),
        Ok(_) => Err(format!(
            "Diagnostic template override at {} is unavailable without legacy-jinja support.",
            path.display()
        )),
    }
}

#[allow(clippy::print_stderr)]
pub(crate) fn report(error: &str) {
    eprintln!("{error}");
}
