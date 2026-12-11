// SPDX-License-Identifier: Apache-2.0

//! Preview a V1 body and its V2 projection refusal without loading a registry.

use std::fs;
use std::io::{self, Write};
use std::path::Path;
use std::process::Command;

use weaver_common::diagnostic::DiagnosticMessages;

use super::cue::cue_error;
use super::cue_directory_check::{decode_yaml, run};

pub(super) fn preview(path: &Path) -> Result<(), DiagnosticMessages> {
    if !matches!(
        path.extension().and_then(|ext| ext.to_str()),
        Some("yaml" | "yml")
    ) || !fs::symlink_metadata(path).map_err(cue_error)?.is_file()
    {
        return Err(cue_error("expected one regular V1 YAML event definition"));
    }
    let source = path
        .to_str()
        .ok_or_else(|| cue_error("preview source path must be valid UTF-8"))?;
    let stage = tempfile::tempdir().map_err(cue_error)?;
    let temp = stage.path();
    let authored = decode_yaml(temp, path, "authored", &["_v1BodyPreviewDocuments"])?;
    let schema = temp.join("registry.cue");
    fs::write(&schema, include_str!("../../cue-native/registry.cue")).map_err(cue_error)?;
    let projection = temp.join("preview.cue");
    fs::write(
        &projection,
        include_str!("../../cue-native/v1-event-body-preview.cue"),
    )
    .map_err(cue_error)?;
    let bytes = run(
        temp,
        Command::new("cue")
            .args(["export", "--out", "json", "-e", "v1EventBodyPreview"])
            .arg("-t")
            .arg(format!("source_path={source}"))
            .arg(schema)
            .arg(projection)
            .arg(authored),
        "could not preview V1 event body",
    )?;
    // No artifact writer or canonical event projection is used in this mode.
    io::stdout().lock().write_all(&bytes).map_err(cue_error)
}
