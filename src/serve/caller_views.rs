// SPDX-License-Identifier: Apache-2.0

//! Startup-only declarative signal and attribute views for the frozen local CUE registry.

use std::collections::BTreeMap;
use std::fmt::Write as _;
use std::fs;
use std::io::Read;
use std::path::Path;
use std::process::Command;

use axum::{body::Bytes, http::HeaderValue};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use weaver_common::diagnostic::DiagnosticMessages;

use crate::registry::cue::{cue_error, CueRegistry};

use super::types::{EventSummary, MetricInventoryRow};
use weaver_semconv::v2::{metric::InstrumentSpec, span::SpanKindSpec};

const CONFIG_BYTES: u64 = 32 * 1024;
const VIEW_BYTES: usize = 16 * 1024;
const TOTAL_BYTES: usize = 64 * 1024;
const RESERVED: [&str; 3] = ["schema-url", "event-summary", "metric-inventory"];

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ViewFile {
    views: BTreeMap<String, NamedView>,
}

#[derive(Deserialize, Serialize)]
#[serde(tag = "source", rename_all = "kebab-case", deny_unknown_fields)]
enum NamedView {
    EventSummary {
        stability: Stability,
    },
    MetricsRequiringAttribute {
        attribute_key: String,
        stability: Stability,
    },
    MetricInventory {
        instrument: InstrumentSpec,
        stability: Stability,
    },
    SpanSamplingKeys {
        kind: SpanKindSpec,
        stability: Stability,
    },
    SpanSummary {
        kind: SpanKindSpec,
        stability: Stability,
    },
    EventRequiredKeys {
        namespace: String,
        stability: Stability,
    },
    AttributeKeyInventory {
        namespace: String,
        stability: Stability,
    },
    EntityIdentitySummary {
        stability: Stability,
    },
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
enum Stability {
    Stable,
    Development,
}

// Serialize in the pinned jq projection's lexical key order.
#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct SpanSummary {
    kind: SpanKindSpec,
    stability: Stability,
    r#type: String,
}

// Identity keys only; this browse view does not transmit attribute data.
#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct EntityIdentitySummary {
    identity_keys: Vec<String>,
    stability: Stability,
    r#type: String,
}

// Emit canonical identities only; attribute descriptions, annotations and
// values are not part of this projection.
#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct AttributeKeyInventoryRow {
    key: String,
    stability: Stability,
}

// Required binding identities only; conditional and recommended keys are omitted.
#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct EventRequiredKeysRow {
    name: String,
    required_attributes: Vec<String>,
    stability: Stability,
}

// Only exact sampling_relevant=true binding keys; no attribute data is sent.
#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct SpanSamplingKeysRow {
    kind: SpanKindSpec,
    sampling_keys: Vec<String>,
    stability: Stability,
    r#type: String,
}

// The reverse lookup discloses metric identity and type only.
#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct RequiredAttributeMetricRow {
    instrument: InstrumentSpec,
    name: String,
    stability: Stability,
    unit: String,
}

fn load(path: &Path) -> Result<ViewFile, DiagnosticMessages> {
    if path.extension().and_then(|ext| ext.to_str()) != Some("cue")
        || path.to_string_lossy().contains("://")
    {
        return Err(cue_error("expected a local .cue serve view file"));
    }
    let meta = fs::symlink_metadata(path).map_err(cue_error)?;
    if !meta.is_file() || meta.len() > CONFIG_BYTES {
        return Err(cue_error(
            "serve view configuration must be a regular local file of at most 32 KiB",
        ));
    }
    let mut data = Vec::new();
    let _ = fs::File::open(path)
        .map_err(cue_error)?
        .take(CONFIG_BYTES + 1)
        .read_to_end(&mut data)
        .map_err(cue_error)?;
    if data.len() as u64 > CONFIG_BYTES {
        return Err(cue_error("serve view configuration exceeds 32 KiB"));
    }
    let stage = tempfile::tempdir().map_err(cue_error)?;
    let source = stage.path().join("source.cue");
    let config = stage.path().join("config.cue");
    fs::write(&source, data).map_err(cue_error)?;
    fs::write(
        &config,
        include_str!("../../cue-native/serve-caller-view-config.cue"),
    )
    .map_err(cue_error)?;
    let output = Command::new("cue")
        .current_dir(stage.path())
        .env("CUE_REGISTRY", "none")
        .env("CUE_CACHE_DIR", stage.path().join("cue-cache"))
        .args(["export", "--out", "json"])
        .arg(config)
        .arg(source)
        .output()
        .map_err(|e| cue_error(format!("could not run CUE serve view: {e}")))?;
    if !output.status.success() {
        return Err(cue_error(format!(
            "could not evaluate CUE serve view: {}",
            String::from_utf8_lossy(&output.stderr).trim()
        )));
    }
    // Deserialize the entire public package and reject anything else. Do
    // not stage user-authored expressions beside the resolved registry.
    let value: ViewFile = serde_json::from_slice(&output.stdout).map_err(cue_error)?;
    if !(1..=8).contains(&value.views.len())
        || value
            .views
            .keys()
            .any(|name| RESERVED.contains(&name.as_str()))
    {
        return Err(cue_error(
            "serve view requires 1–8 names distinct from the built-in views",
        ));
    }
    Ok(value)
}

pub(super) fn browse_digest(bytes: &[u8]) -> Result<HeaderValue, DiagnosticMessages> {
    let mut hash = Sha256::new();
    hash.update(b"weaver:serve-browse-json:v1\n");
    hash.update(bytes);
    HeaderValue::from_str(&format!("{:x}", hash.finalize())).map_err(cue_error)
}

pub(super) fn prepare(
    cue: &mut CueRegistry,
    path: &Path,
) -> Result<BTreeMap<String, Bytes>, DiagnosticMessages> {
    let ViewFile { views } = load(path)?;
    let mut encoded = String::from("package registry\n_serveCallerViews: close({\n");
    for (name, view) in &views {
        let name = serde_json::to_string(name).map_err(cue_error)?;
        let view = serde_json::to_string(view).map_err(cue_error)?;
        writeln!(encoded, "{name}: close({view})").expect("writing to a string");
    }
    encoded.push_str("})\n");
    cue.attach_projections(&[
        (
            "serve_caller_views.cue",
            include_str!("../../cue-native/serve-caller-views.cue"),
        ),
        ("serve_caller_view_data.cue", &encoded),
    ])?;
    let answers: BTreeMap<String, serde_json::Value> = cue.export("serveCallerViewResults")?;
    if !answers.keys().eq(views.keys()) {
        return Err(cue_error(
            "CUE serve views differ from the configured names",
        ));
    }
    let mut total = 0;
    let mut prepared = BTreeMap::new();
    for (name, rows) in answers {
        let bytes = match &views[&name] {
            NamedView::EventSummary { .. } => {
                let rows: Vec<EventSummary> = serde_json::from_value(rows).map_err(cue_error)?;
                encode_rows(&rows, |row| &row.name)?
            }
            NamedView::SpanSamplingKeys { .. } => {
                let rows: Vec<SpanSamplingKeysRow> =
                    serde_json::from_value(rows).map_err(cue_error)?;
                if rows.iter().any(|row| {
                    row.sampling_keys.len() > 32
                        || row.sampling_keys.iter().any(|key| key.len() > 256)
                }) {
                    return Err(cue_error("CUE serve span sampling key limit exceeded"));
                }
                encode_rows(&rows, |row| &row.r#type)?
            }
            NamedView::SpanSummary { .. } => {
                let rows: Vec<SpanSummary> = serde_json::from_value(rows).map_err(cue_error)?;
                encode_rows(&rows, |row| &row.r#type)?
            }
            NamedView::EntityIdentitySummary { .. } => {
                let rows: Vec<EntityIdentitySummary> =
                    serde_json::from_value(rows).map_err(cue_error)?;
                if rows.iter().any(|row| {
                    row.identity_keys.len() > 32
                        || row.identity_keys.iter().any(|key| key.len() > 256)
                }) {
                    return Err(cue_error("CUE serve entity identity key limit exceeded"));
                }
                encode_rows(&rows, |row| &row.r#type)?
            }
            NamedView::EventRequiredKeys { .. } => {
                let rows: Vec<EventRequiredKeysRow> =
                    serde_json::from_value(rows).map_err(cue_error)?;
                if rows.iter().any(|row| {
                    row.required_attributes.len() > 32
                        || row.required_attributes.iter().any(|key| key.len() > 256)
                }) {
                    return Err(cue_error("CUE serve event required key limit exceeded"));
                }
                encode_rows(&rows, |row| &row.name)?
            }
            NamedView::AttributeKeyInventory { .. } => {
                let rows: Vec<AttributeKeyInventoryRow> =
                    serde_json::from_value(rows).map_err(cue_error)?;
                encode_rows(&rows, |row| &row.key)?
            }
            NamedView::MetricsRequiringAttribute { .. } => {
                let rows: Vec<RequiredAttributeMetricRow> =
                    serde_json::from_value(rows).map_err(cue_error)?;
                encode_rows(&rows, |row| &row.name)?
            }
            NamedView::MetricInventory { .. } => {
                let rows: Vec<MetricInventoryRow> =
                    serde_json::from_value(rows).map_err(cue_error)?;
                check_rows(&rows, |row| &row.name)?;
                // Stock jq filters serialize projected object keys in lexical order.
                // Keep the typed row check before converting to that wire order.
                let ordered: Vec<BTreeMap<String, serde_json::Value>> = rows
                    .into_iter()
                    .map(|row| serde_json::to_value(row).and_then(serde_json::from_value))
                    .collect::<Result<_, _>>()
                    .map_err(cue_error)?;
                serde_json::to_vec(&ordered).map_err(cue_error)?
            }
        };
        total += bytes.len();
        if bytes.len() > VIEW_BYTES || total > TOTAL_BYTES {
            return Err(cue_error("CUE serve view response byte limit exceeded"));
        }
        let _ = prepared.insert(name, Bytes::from(bytes));
    }
    Ok(prepared)
}

fn encode_rows<T: Serialize>(
    rows: &[T],
    name: impl Fn(&T) -> &str,
) -> Result<Vec<u8>, DiagnosticMessages> {
    check_rows(rows, name)?;
    serde_json::to_vec(rows).map_err(cue_error)
}

fn check_rows<T>(rows: &[T], name: impl Fn(&T) -> &str) -> Result<(), DiagnosticMessages> {
    if rows.len() > 50 || rows.iter().any(|row| name(row).len() > 256) {
        return Err(cue_error("CUE serve view row limit exceeded"));
    }
    Ok(())
}
