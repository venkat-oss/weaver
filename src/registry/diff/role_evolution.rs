// SPDX-License-Identifier: Apache-2.0

//! Linux-only staged host for the source-pinned SemConv role projection.

use super::{cue_error, DiagnosticMessages, ExitDirectives, Path};
#[cfg(target_os = "linux")]
use super::{write_native_view, CueRegistry};
#[cfg(target_os = "linux")]
use serde::Deserialize;
#[cfg(target_os = "linux")]
use std::io::Read;

#[cfg(target_os = "linux")]
fn read_json(path: &Path, limit: u64) -> Result<String, DiagnosticMessages> {
    use rustix::fs::{open, Mode, OFlags};

    let flags = OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC;
    let fd = open(path, flags, Mode::empty()).map_err(cue_error)?;
    let file = std::fs::File::from(fd);
    let meta = file.metadata().map_err(cue_error)?;
    if !meta.is_file() || !(1..=limit).contains(&meta.len()) {
        return Err(cue_error(
            "pinned role evolution requires a bounded regular JSON file",
        ));
    }
    let mut raw = String::new();
    let bytes_read = file
        .take(limit + 1)
        .read_to_string(&mut raw)
        .map_err(cue_error)?;
    if bytes_read as u64 != meta.len() {
        return Err(cue_error(
            "pinned role evolution JSON size changed while reading",
        ));
    }
    Ok(raw)
}

// Only a lexical ambiguity guard. The original JSON, including encoded YAML
// bytes and Unicode, goes unchanged to the canonical CUE contract.
#[cfg(target_os = "linux")]
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Map {
    #[serde(rename = "mapping_version")]
    _version: String,
    #[serde(rename = "sources")]
    _sources: Sources,
}

#[cfg(target_os = "linux")]
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Sources {
    #[serde(rename = "prior_schema")]
    _prior: String,
    #[serde(rename = "rollout_schema")]
    _rollout: String,
    #[serde(rename = "deprecated_model")]
    _deprecated: String,
    #[serde(rename = "head_model")]
    _head: String,
}

#[cfg(target_os = "linux")]
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Record {
    #[serde(rename = "direction")]
    _direction: String,
    #[serde(rename = "value")]
    _projection: Projection,
}

#[cfg(target_os = "linux")]
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Projection {
    #[serde(rename = "schema_url")]
    _schema: String,
    #[serde(rename = "record_id")]
    _identity: String,
    #[serde(rename = "attributes")]
    _attributes: Vec<Attribute>,
}

#[cfg(target_os = "linux")]
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Attribute {
    #[serde(rename = "key")]
    _key: String,
    #[serde(rename = "value")]
    _value: Value,
}

#[cfg(target_os = "linux")]
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Value {
    #[serde(rename = "kind")]
    _kind: String,
    #[serde(rename = "value")]
    _data: serde_json::Value,
}

#[cfg(target_os = "linux")]
pub(super) fn run(
    mapping: &Path,
    record: Option<&Path>,
) -> Result<ExitDirectives, DiagnosticMessages> {
    use std::fmt::Write as _;

    let raw = read_json(mapping, 128 * 1024)?;
    let _: Map = serde_json::from_str(&raw).map_err(cue_error)?;
    let literal = |value: &str| serde_json::to_string(value).map_err(cue_error);
    let mut input = format!(
        "package registry\nimport \"encoding/json\"\nroleEvolutionMapping: json.Unmarshal({})\n",
        literal(&raw)?,
    );
    let evaluate = |source: &str, expression| -> Result<Vec<u8>, DiagnosticMessages> {
        let overlays = [
            (
                "evolution_projection_seed.cue",
                include_str!("../../../cue-native/evolution-projection-seed.cue"),
            ),
            (
                "enduser_role_evolution.cue",
                include_str!("../../../cue-native/enduser-role-evolution.cue"),
            ),
            ("role_evolution_input.cue", source),
        ];
        let evaluator = CueRegistry::snapshot_offline(&[], None, &overlays)?;
        let _ = evaluator.validate()?;
        evaluator.export_raw(expression, "json")
    };

    // Exact source pins and mapping contract must succeed before record I/O.
    let plan = evaluate(&input, "roleEvolutionPlan")?;
    let data = if let Some(record) = record {
        let raw = read_json(record, 16 * 1024)?;
        let _: Record = serde_json::from_str(&raw).map_err(cue_error)?;
        writeln!(
            input,
            "roleEvolutionRecord: json.Unmarshal({})",
            literal(&raw)?
        )
        .map_err(cue_error)?;
        evaluate(&input, "roleEvolutionResult")?
    } else {
        plan
    };
    write_native_view(None, "role-evolution.json", &data)?;
    Ok(ExitDirectives {
        exit_code: 0,
        warnings: None,
    })
}

#[cfg(not(target_os = "linux"))]
pub(super) fn run(_: &Path, _: Option<&Path>) -> Result<ExitDirectives, DiagnosticMessages> {
    Err(cue_error("pinned role evolution currently requires Linux"))
}
