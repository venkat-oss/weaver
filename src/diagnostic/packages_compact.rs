// SPDX-License-Identifier: Apache-2.0

//! Fixed renderer for scoped Weaver Packages diagnostic data.

use std::fs;
use std::io::{self, Write};
use std::process::Command;

use weaver_common::diagnostic::DiagnosticMessages;

use crate::{CmdResult, ExitDirectives};

pub(crate) const FORMAT: &str = "cue-packages-compact-json";
const PROJECTOR: &str = include_str!("../../cue-native/packages-compact-diagnostics.cue");
const MAX_CAPTURE: usize = 128 * 1024;
const MAX_REPORT: usize = 6 * MAX_CAPTURE;

#[derive(Default)]
struct BoundedCapture(Vec<u8>);

impl Write for BoundedCapture {
    fn write(&mut self, data: &[u8]) -> io::Result<usize> {
        if data.len() > MAX_CAPTURE - self.0.len() {
            return Err(io::Error::other(
                "diagnostic capture exceeds the fixed format limit",
            ));
        }
        self.0.extend_from_slice(data);
        Ok(data.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

fn render(messages: &DiagnosticMessages) -> Result<Vec<u8>, &'static str> {
    // Serializing the in-memory typed report avoids ambiguous raw JSON
    // capture keys. CUE makes every row's domain and projection decisions.
    let mut capture = BoundedCapture::default();
    serde_json::to_writer(&mut capture, messages)
        .map_err(|_| "could not serialize diagnostics within the fixed format limit")?;
    let staging = tempfile::tempdir().map_err(|_| "could not stage the diagnostic renderer")?;
    fs::write(staging.path().join("projection.cue"), PROJECTOR)
        .and_then(|_| fs::write(staging.path().join("diagnostics.json"), capture.0))
        .map_err(|_| "could not stage the diagnostic report")?;
    let result = Command::new("cue")
        .current_dir(staging.path())
        .env("CUE_REGISTRY", "none")
        .env("CUE_CACHE_DIR", staging.path().join("cue-cache"))
        .args([
            "export",
            "projection.cue",
            "diagnostics.json",
            "-l",
            "diagnostics:",
            "-e",
            "packagesCompactDiagnosticText",
            "--out",
            "text",
        ])
        .output()
        .map_err(|_| "could not run cue on PATH")?;
    if !result.status.success() || !result.stderr.is_empty() {
        return Err("fixed diagnostic format does not admit this report");
    }
    if result.stdout.is_empty()
        || result.stdout.len() > MAX_REPORT
        || !result.stdout.ends_with(b"\n")
    {
        return Err("fixed diagnostic renderer did not produce a complete report");
    }
    Ok(result.stdout)
}

pub(crate) fn process(result: CmdResult) -> ExitDirectives {
    let (mut directive, messages) = match result.command_result {
        Ok(directive) => (directive.clone(), directive.warnings),
        // Match process_diagnostics: a warnings-only Err is a successful
        // check; diagnostic selection cannot turn a report into a check.
        Err(messages) => (
            ExitDirectives {
                exit_code: i32::from(messages.has_error()),
                warnings: None,
            },
            Some(messages),
        ),
    };
    if let Some(messages) = messages.filter(|messages| !messages.is_empty()) {
        let rendered = render(&messages).and_then(|bytes| {
            let outcome = if result.diagnostics.diagnostic_stdout {
                io::stdout().lock().write_all(&bytes)
            } else {
                io::stderr().lock().write_all(&bytes)
            };
            outcome.map_err(|_| "could not write the diagnostic report")
        });
        if let Err(reason) = rendered {
            // Never feed these errors through a different renderer or emit
            // the unchecked captured data, even when stdout was requested.
            super::preflight::report(reason);
            directive.exit_code = 1;
        }
    }
    directive
}
