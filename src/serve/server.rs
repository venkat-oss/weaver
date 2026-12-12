// SPDX-License-Identifier: Apache-2.0

//! Axum server setup for the weaver serve command.

#![allow(clippy::needless_for_each)]

use std::net::SocketAddr;
use std::sync::Arc;

use axum::{
    extract::State,
    http::{header, StatusCode},
    response::{Html, IntoResponse},
    routing::get,
    Json, Router,
};
use miette::Diagnostic;
use serde::Serialize;
use tower_http::cors::{Any, CorsLayer};
use utoipa::OpenApi;
use weaver_forge::v2::{
    attribute::Attribute, entity::Entity, event::Event, metric::Metric,
    registry::ForgeResolvedRegistry, span::Span,
};
use weaver_semconv::v2::deprecated::Deprecated;
use weaver_semconv::v2::stability::Stability;

use super::handlers;
use super::types::{BrowseProjections, SearchResponse};
use super::ui::UI_DIST;
use weaver_search::{ScoredResult, SearchContext, SearchResult, SearchSort, SearchType};

/// Shared application state for all request handlers.
pub struct AppState {
    /// The resolved registry loaded at startup.
    pub registry: ForgeResolvedRegistry,
    /// Pre-built search context for fast lookups.
    pub search_ctx: SearchContext,
    /// Full registry statistics, serialized once at startup and served verbatim.
    pub stats_json: String,
    pub(super) browse_projections: Option<BrowseProjections>,
}

/// Error type for server operations.
#[derive(Debug, thiserror::Error, Serialize, Diagnostic)]
pub enum Error {
    /// IO error
    #[error("IO error: {error}")]
    Io {
        /// The error message.
        error: String,
    },
    /// JSON serialization error
    #[error("Serialization error: {error}")]
    Serialization {
        /// The error message.
        error: String,
    },
}

impl From<std::io::Error> for Error {
    fn from(err: std::io::Error) -> Self {
        Error::Io {
            error: err.to_string(),
        }
    }
}

impl From<serde_json::Error> for Error {
    fn from(err: serde_json::Error) -> Self {
        Error::Serialization {
            error: err.to_string(),
        }
    }
}

/// OpenAPI documentation for the Weaver API.
#[derive(OpenApi)]
#[openapi(
    info(
        title = "Weaver API",
        version = "0.0.1",
        description = "REST API for OpenTelemetry Weaver registry, search, schemas and more.",
        contact(
            name = "OpenTelemetry",
            url = "https://github.com/open-telemetry/weaver"
        ),
        license(
            name = "Apache-2.0",
            url = "https://www.apache.org/licenses/LICENSE-2.0"
        )
    ),
    paths(
        handlers::health,
        handlers::get_schema,
        handlers::get_registry_stats,
        handlers::get_registry_attribute,
        handlers::get_registry_metric,
        handlers::get_registry_span,
        handlers::get_registry_event,
        handlers::get_registry_entity,
        handlers::search_registry,
        handlers::filter_registry,
        handlers::project_registry,
        handlers::list_configured_views,
    ),
    components(
        schemas(
            SearchType,
            SearchSort,
            SearchResponse,
            SearchResult,
            ScoredResult<Attribute>,
            ScoredResult<Metric>,
            ScoredResult<Span>,
            ScoredResult<Event>,
            ScoredResult<Entity>,
            Attribute,
            Metric,
            Span,
            Event,
            Entity,
            Stability,
            Deprecated,
        )
    ),
    tags(
        (name = "health", description = "Health check endpoints"),
        (name = "schemas", description = "JSON schema endpoints"),
        (name = "registry", description = "Registry stats, search, and resource lookup"),
    )
)]
pub struct ApiDoc;

/// Handler for serving the OpenAPI specification.
async fn openapi_spec() -> Json<utoipa::openapi::OpenApi> {
    let mut api = ApiDoc::openapi();
    let _ = api.paths.paths.remove("/api/v1/registry/projection/{name}");
    let _ = api.paths.paths.remove("/api/v1/registry/projection");
    Json(api)
}

async fn no_jq_openapi_spec() -> Json<utoipa::openapi::OpenApi> {
    let Json(mut api) = openapi_spec().await;
    let _ = api.paths.paths.remove("/api/v1/registry/filter");
    Json(api)
}

async fn cue_openapi_spec(State(state): State<Arc<AppState>>) -> Json<utoipa::openapi::OpenApi> {
    let mut api = ApiDoc::openapi();
    let _ = api.paths.paths.remove("/api/v1/registry/filter");
    if !state
        .browse_projections
        .as_ref()
        .is_some_and(|p| p.caller_view_catalog.is_some())
    {
        let _ = api.paths.paths.remove("/api/v1/registry/projection");
    }
    Json(api)
}

async fn cue_filter_unavailable() -> impl IntoResponse {
    (
        StatusCode::NOT_IMPLEMENTED,
        Json(serde_json::json!({"error": "jq filters are unavailable in CUE browse mode"})),
    )
}

async fn build_filter_unavailable() -> impl IntoResponse {
    (
        StatusCode::NOT_IMPLEMENTED,
        Json(serde_json::json!({"error": "jq filters are unavailable without legacy-jq support"})),
    )
}

pub(super) enum ServeMode {
    Legacy,
    CueBrowse(BrowseProjections),
}

/// Run the API server.
///
/// # Arguments
///
/// * `bind_addr` - The address to bind the server to.
/// * `registry` - The resolved V2 registry to serve.
/// * `stats_json` - Full registry statistics, pre-serialized to JSON at startup.
/// * `cors_origins` - Optional CORS origins. Use "*" for any origin, comma-separated for specific origins, or None for no CORS.
pub(super) async fn run_server(
    bind_addr: SocketAddr,
    registry: ForgeResolvedRegistry,
    stats_json: String,
    cors_origins: Option<&str>,
    mode: ServeMode,
) -> Result<(), Error> {
    // Build search context once at startup
    let search_ctx = SearchContext::from_registry(&registry);

    let browse_projections = match mode {
        ServeMode::CueBrowse(projections) => Some(projections),
        ServeMode::Legacy => None,
    };
    let cue_browse = browse_projections.is_some();
    let has_configured_views = browse_projections
        .as_ref()
        .is_some_and(|p| p.caller_view_catalog.is_some());
    let state = Arc::new(AppState {
        registry,
        search_ctx,
        stats_json,
        browse_projections,
    });

    let mut app = Router::new()
        // Health check
        .route("/health", get(handlers::health))
        // Schemas
        .route("/api/v1/schema/{name}", get(handlers::get_schema))
        // Registry stats
        .route("/api/v1/registry/stats", get(handlers::get_registry_stats))
        // Individual resources
        .route(
            "/api/v1/registry/attribute/{key}",
            get(handlers::get_registry_attribute),
        )
        .route(
            "/api/v1/registry/metric/{name}",
            get(handlers::get_registry_metric),
        )
        .route(
            "/api/v1/registry/span/{type}",
            get(handlers::get_registry_span),
        )
        .route(
            "/api/v1/registry/event/{name}",
            get(handlers::get_registry_event),
        )
        .route(
            "/api/v1/registry/entity/{type}",
            get(handlers::get_registry_entity),
        )
        // Search
        .route("/api/v1/registry/search", get(handlers::search_registry))
        // UI fallback - serves embedded static files
        .fallback(serve_ui);
    app = if cue_browse {
        app.route("/api/v1/registry/filter", get(cue_filter_unavailable))
            .route(
                "/api/v1/registry/projection/{name}",
                get(handlers::project_registry),
            )
            .route("/api/v1/openapi.json", get(cue_openapi_spec))
    } else if weaver_forge::JQ_AVAILABLE {
        app.route("/api/v1/registry/filter", get(handlers::filter_registry))
            .route("/api/v1/openapi.json", get(openapi_spec))
    } else {
        app.route("/api/v1/registry/filter", get(build_filter_unavailable))
            .route("/api/v1/openapi.json", get(no_jq_openapi_spec))
    };

    if has_configured_views {
        app = app.route(
            "/api/v1/registry/projection",
            get(handlers::list_configured_views),
        );
    }

    // Configure CORS if origins are specified
    if let Some(origins) = cors_origins {
        use tower_http::cors::AllowOrigin;

        let cors = if origins == "*" {
            // Allow any origin
            CorsLayer::new()
                .allow_origin(Any)
                .allow_methods(Any)
                .allow_headers(Any)
        } else {
            // Parse comma-separated origins
            let origin_list: Vec<_> = origins
                .split(',')
                .map(|s| s.trim().parse().expect("Invalid origin URL"))
                .collect();

            CorsLayer::new()
                .allow_origin(AllowOrigin::list(origin_list))
                .allow_methods(Any)
                .allow_headers(Any)
        };

        app = app.layer(cors);
    }

    let listener = tokio::net::TcpListener::bind(bind_addr).await?;

    log::info!("HTTP server listening on {}", listener.local_addr()?);

    axum::serve(listener, app.with_state(state)).await?;

    Ok(())
}

/// Serve embedded UI files with SPA fallback.
async fn serve_ui(uri: axum::http::Uri) -> impl IntoResponse {
    let path = uri.path().trim_start_matches('/');

    // Try to find the exact file in embedded assets
    if let Some(file) = UI_DIST.get_file(path) {
        let mime = mime_guess::from_path(path).first_or_octet_stream();
        return (
            StatusCode::OK,
            [(header::CONTENT_TYPE, mime.as_ref())],
            file.contents(),
        )
            .into_response();
    }

    // For SPA routing: serve index.html for any non-file paths
    if let Some(index) = UI_DIST.get_file("index.html") {
        return Html(index.contents_utf8().unwrap_or_default()).into_response();
    }

    // No UI available
    (StatusCode::NOT_FOUND, "UI not available").into_response()
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Regression test for the OpenAPI schema generation.
    ///
    /// Recursive schemas such as `EntityAssociation` (a `one_of`/`all_of` tree)
    /// must break their cycle with `#[schema(no_recursion)]`; otherwise
    /// `ApiDoc::openapi()` inlines them forever and overflows the stack, taking
    /// down the whole `weaver serve` process when `/api/v1/openapi.json` is hit.
    #[test]
    fn openapi_spec_generates_without_overflow() {
        let doc = ApiDoc::openapi();
        assert!(!doc.paths.paths.is_empty(), "expected at least one path");

        let components = doc.components.expect("components should be present");
        assert!(
            components.schemas.contains_key("EntityAssociation"),
            "the recursive EntityAssociation schema should be registered as a component",
        );
        let provenance = components
            .schemas
            .get("Provenance")
            .expect("Provenance should be registered as a component");
        let provenance_json = serde_json::to_value(provenance).unwrap();
        assert_eq!(
            provenance_json["properties"]["source"]["type"],
            serde_json::json!(["string", "null"]),
            "Provenance.source (SchemaUrl) should be typed as nullable string: {provenance_json}",
        );
    }

    #[cfg(not(feature = "legacy-jq"))]
    #[tokio::test]
    async fn unavailable_jq_route_reports_unimplemented_and_is_omitted_from_openapi() {
        use axum::response::IntoResponse;

        let response = build_filter_unavailable().await.into_response();
        assert_eq!(response.status(), StatusCode::NOT_IMPLEMENTED);

        let Json(spec) = no_jq_openapi_spec().await;
        assert!(!spec.paths.paths.contains_key("/api/v1/registry/filter"));
        assert!(spec.paths.paths.contains_key("/api/v1/registry/search"));
    }
}
