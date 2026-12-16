// SPDX-License-Identifier: Apache-2.0

//! Embedded UI assets for the serve command.

use axum::{
    http::{header, StatusCode},
    response::{Html, IntoResponse},
};
use include_dir::{include_dir, Dir};

/// Embedded UI distribution files.
/// These are built from the ui/ directory using `npm run build`.
#[cfg(weaver_bazel)]
static UI_DIST: Dir<'_> = include_dir!("$WEAVER_UI_DIST");

#[cfg(not(weaver_bazel))]
static UI_DIST: Dir<'_> = include_dir!("ui/dist");

/// Serve embedded UI files with SPA fallback.
pub(super) async fn serve_ui(uri: axum::http::Uri) -> impl IntoResponse {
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
