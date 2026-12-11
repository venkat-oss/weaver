// SPDX-License-Identifier: Apache-2.0

//! Bounded, immutable CUE advice plan consumed by the native MCP transport.

use std::collections::BTreeMap;

use regex::Regex;
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};

use crate::McpError;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct PlanData {
    ready: bool,
    limits: Limits,
    missing: Missing,
    by_key: BTreeMap<String, Entry>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Limits {
    key_pattern: String,
    key_max_runes: usize,
    value_max_runes: usize,
    max_batch: usize,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Missing {
    id: String,
    level: Level,
    prefix: String,
    suffix: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Entry {
    findings: Vec<Finding>,
}

#[derive(Clone, Copy, Deserialize, JsonSchema, Serialize)]
#[serde(rename_all = "snake_case")]
enum Level {
    Violation,
}

#[derive(Clone, Deserialize, JsonSchema, Serialize)]
#[serde(deny_unknown_fields)]
struct Finding {
    id: String,
    level: Level,
    message: String,
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
enum OutputKind {
    FindingsOnly,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(crate) struct Request {
    output: OutputKind,
    samples: Vec<Sample>,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Sample {
    attribute: Attribute,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Attribute {
    name: String,
    value: String,
}

#[derive(JsonSchema, Serialize)]
struct Row {
    name: String,
    findings: Vec<Finding>,
}

#[derive(JsonSchema, Serialize)]
pub(crate) struct Report {
    findings: Vec<Row>,
    total_samples_checked: usize,
    samples_with_findings: usize,
}

/// A checked, immutable startup projection. Does not retain file names,
/// shells, CUE programs, or any service reconfiguration capability.
pub struct CueAdvicePlan {
    data: PlanData,
    key: Regex,
}

impl CueAdvicePlan {
    /// Decode a host-produced bounded CUE decision plan.
    ///
    /// # Errors
    ///
    /// Returns an error for a malformed, unready or out-of-bounds plan.
    pub fn from_json(bytes: &[u8]) -> Result<Self, McpError> {
        let data: PlanData =
            serde_json::from_slice(bytes).map_err(|e| McpError::new(e.to_string()))?;
        if !data.ready
            || !(1..=64).contains(&data.limits.max_batch)
            || !(1..=128).contains(&data.limits.key_max_runes)
            || !(1..=256).contains(&data.limits.value_max_runes)
            || data.by_key.len() > 4224
            || data.missing.id != "missing_attribute"
        {
            return Err(McpError::new("invalid CUE MCP advice plan bounds"));
        }
        let key = Regex::new(&data.limits.key_pattern).map_err(|e| McpError::new(e.to_string()))?;
        if data.by_key.iter().any(|(name, entry)| {
            name.chars().count() > data.limits.key_max_runes
                || !key.is_match(name)
                || entry.findings.len() > 2
        }) {
            return Err(McpError::new("invalid CUE MCP advice entry"));
        }
        Ok(Self { data, key })
    }

    pub(crate) fn evaluate(&self, request: Request) -> Result<Report, &'static str> {
        let OutputKind::FindingsOnly = request.output;
        let total_samples_checked = request.samples.len();
        if !(1..=self.data.limits.max_batch).contains(&total_samples_checked) {
            return Err("CUE advice sample count outside bounds");
        }
        // Check every request item before producing any part of the report.
        for sample in &request.samples {
            let attribute = &sample.attribute;
            if attribute.name.chars().count() > self.data.limits.key_max_runes
                || !self.key.is_match(&attribute.name)
                || attribute.value.chars().count() > self.data.limits.value_max_runes
            {
                return Err("invalid CUE standalone string attribute");
            }
        }
        let mut findings = Vec::new();
        for sample in request.samples {
            let name = sample.attribute.name;
            let findings_for_key = match self.data.by_key.get(&name) {
                Some(entry) => entry.findings.clone(),
                None => {
                    let missing = &self.data.missing;
                    vec![Finding {
                        id: missing.id.clone(),
                        level: missing.level,
                        message: format!("{}{name}{}", missing.prefix, missing.suffix),
                    }]
                }
            };
            if !findings_for_key.is_empty() {
                findings.push(Row {
                    name,
                    findings: findings_for_key,
                });
            }
        }
        Ok(Report {
            samples_with_findings: findings.len(),
            findings,
            total_samples_checked,
        })
    }
}
