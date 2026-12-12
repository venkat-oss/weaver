// SPDX-License-Identifier: Apache-2.0

//! API request and response types for the serve command.

use serde::{Deserialize, Serialize};
use utoipa::{IntoParams, ToSchema};
use weaver_resolved_schema::v2::stats::Stats;
use weaver_search::{SearchResult, SearchSort, SearchType};
use weaver_semconv::v2::{metric::InstrumentSpec, stability::Stability};

/// Registry stats response.
///
/// Serves the full output of `weaver registry stats` (the same `Stats` struct
/// computed by the CLI) so the UI can render detailed breakdowns and charts.
#[derive(Debug, Serialize)]
pub struct RegistryStatsResponse {
    /// The schema URL.
    pub schema_url: String,
    /// The resolved schema version these stats were computed from.
    pub version: &'static str,
    /// The full registry and refinement statistics.
    #[serde(flatten)]
    pub stats: Stats,
}

/// Query parameters for search endpoint.
#[derive(Debug, Deserialize, IntoParams)]
pub struct SearchParams {
    /// Search query string (optional for browse mode).
    #[param(example = "http")]
    pub q: Option<String>,
    /// Filter by type.
    #[serde(rename = "type", default)]
    #[param(rename = "type")]
    pub search_type: SearchType,
    /// Filter by stability level.
    pub stability: Option<Stability>,
    /// Filter by deprecation status: `true` for only deprecated, `false` to exclude deprecated, omitted for all.
    pub deprecated: Option<bool>,
    /// Sort order for search results (`default`, `name`, `stability`, or `deprecated`).
    #[serde(default)]
    pub sort: SearchSort,
    /// Legacy alias to exclude deprecated items when `deprecated` is omitted (default: false).
    /// If `deprecated` is explicitly provided, it takes precedence over `hide_deprecated`.
    #[deprecated(note = "Use `deprecated=false` instead")]
    #[serde(default)]
    pub hide_deprecated: bool,
    /// Maximum number of results (default: 50).
    // The maximum must match weaver_search::MAX_SEARCH_LIMIT (enforced there).
    #[serde(default = "default_search_limit")]
    #[param(maximum = 1000)]
    pub limit: usize,
    /// Offset for pagination (default: 0).
    #[serde(default)]
    pub offset: usize,
}

fn default_search_limit() -> usize {
    50
}

/// Search response.
#[derive(Debug, Serialize, ToSchema)]
pub struct SearchResponse {
    /// The original query (None in browse mode).
    pub query: Option<String>,
    /// Total number of matches (for pagination).
    pub total: usize,
    /// Number of results returned.
    pub count: usize,
    /// Offset used for pagination.
    pub offset: usize,
    /// The search results.
    pub results: Vec<SearchResult>,
}

/// Query parameters for filter endpoint.
#[derive(Debug, Deserialize, IntoParams)]
pub struct FilterParams {
    /// JQ Filter string.
    #[param(example = ".")]
    pub filter: Option<String>,
}

/// Fixed CUE-backed views, evaluated once from the validated startup snapshot.
#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct BrowseProjections {
    pub(super) schema_url: String,
    pub(super) event_summary: Vec<EventSummary>,
    pub(super) metric_inventory: Vec<MetricInventoryRow>,
    #[serde(skip)]
    pub(super) caller_views: std::collections::BTreeMap<String, axum::body::Bytes>,
    #[serde(skip)]
    pub(super) caller_view_catalog: Option<axum::body::Bytes>,
    #[serde(skip)]
    pub(super) browse_snapshot_digest: Option<axum::http::HeaderValue>,
}

/// Public identity and stability for a resolved base event.
#[derive(serde::Deserialize, serde::Serialize)]
#[serde(deny_unknown_fields)]
pub(super) struct EventSummary {
    pub(super) name: String,
    stability: Stability,
}

// Metadata and required bindings for a resolved base metric.
#[derive(serde::Deserialize, serde::Serialize)]
#[serde(deny_unknown_fields)]
pub(super) struct MetricInventoryRow {
    pub(super) name: String,
    instrument: InstrumentSpec,
    unit: String,
    stability: Stability,
    required_attributes: Vec<String>,
}
