// SPDX-License-Identifier: Apache-2.0

//! This crate will generate code for markdown files.
//! The entire crate is a rush job to catch feature parity w/ existing python tooling by
//! poorly porting the code into RUST.  We expect to optimise and improve things over time.

use miette::Diagnostic;
use serde::Serialize;
use std::{
    collections::{BTreeMap, BTreeSet},
    fmt, fs,
};
use weaver_common::diagnostic::{DiagnosticMessage, DiagnosticMessages};
use weaver_common::error::{format_errors, WeaverError};
use weaver_diff::diff_output;

mod parser;
mod v1;
mod v2;

/// SnippetGenerator for v1 resolution.
pub use v1::SnippetGenerator;
pub use v2::SnippetGenerator as SnipperGeneratorV2;

use crate::parser::{GenerateMarkdownArgs, WeaverGenerateMarkdownArgs};

/// Errors emitted by this crate.
#[derive(thiserror::Error, Debug, Clone, Serialize, Diagnostic)]
#[non_exhaustive]
pub enum Error {
    /// Using <!-- weaver ... --> is not supported.
    #[error("Weaver snippets are not supported in V1")]
    WeaverSnippetNotSupported,

    /// Thrown when we are unable to find a semconv by id.
    #[error("Could not find: {id}")]
    GroupNotFound {
        /// The id of the semconv lookup
        id: String,
    },

    /// The scoped CUE renderer cannot render a deprecated event.
    #[error("Deprecated event snippet is not supported: {id}")]
    DeprecatedEventSnippet {
        /// The event lookup ID.
        id: String,
    },

    /// Thrown when forcing a group to be a metricl
    #[error("Expected metric: {id}")]
    GroupMustBeMetric {
        /// The id of the semconv lookup that was not a metric.
        id: String,
    },
    /// Thrown when rendering an attribute group, but no attributes remain after filtering.
    #[error("No attributes retained for '{id}' filtering by '{filter}'")]
    GroupHasNoRenderableAttributesAfterFilter {
        /// The id of the semconv lookup.
        id: String,
        /// The filter for which attributes to display.
        filter: String,
    },
    /// Errors thrown when we are running a dry run and markdown doesn't match.
    #[error("Markdown is not equal:\n{}", diff_output(.original, .updated))]
    MarkdownIsNotEqual {
        /// Original markdown value.
        original: String,
        /// Updated markdown value.
        updated: String,
        // TODO - smart diff.
    },
    /// Thrown when snippet header is invalid.
    #[error("Could not parse snippet header: [{header}]")]
    InvalidSnippetHeader {
        /// Markdown snippet identifier <!-- semconv {header} -->
        header: String,
    },

    /// A valid snippet opener was not followed by a closing marker.
    #[error("Missing <!-- endsemconv --> for snippet: [{header}]")]
    UnclosedSemconvSnippet {
        /// The opening marker.
        header: String,
    },

    /// Thrown when a snippet lookup id is not valid.
    #[error("Could not parse snippet id: [{id}]")]
    InvalidSnippetId {
        /// Markdown snipper identifier:  <!-- semconv {id} -->
        id: String,
    },
    /// Errors from using std io library.
    #[error("{0}")]
    StdIoError(String),

    /// Errors from using std fmt library.
    #[error("{error}")]
    StdFmtError {
        /// The error message.
        error: String,
    },

    /// Errors from using weaver_semconv.
    #[error(transparent)]
    SemconvError(#[from] weaver_semconv::Error),

    /// Errors from using weaver_resolver.
    #[error(transparent)]
    ResolverError(#[from] weaver_resolver::Error),

    /// Errors from using weaver_forge.
    #[error(transparent)]
    ForgeError(#[from] weaver_forge::error::Error),

    /// A container for multiple errors.
    #[error("{}", format_errors(.0))]
    CompoundError(Vec<Error>),
}

enum SnippetType {
    Semconv,
    Weaver,
}

/// A trait denoting how to update the contents of a markdown using `semconv` snippet headers.
pub trait MarkdownSnippetGenerator {
    /// Update the contents of a markdown file.
    ///
    /// file: The markdown file.
    /// dry_run: Whether to actually change the file or just report if changes would be made.
    /// attribute_registry_base_url: Legacy mechanism to pass parameters to the snippet templates.
    /// Returns: empty, or an error if one occurred.
    fn update_markdown(
        &self,
        file: &str,
        dry_run: bool,
        attribute_registry_base_url: Option<&str>,
    ) -> Result<(), Error> {
        let original_markdown = fs::read_to_string(file)
            .map_err(|e| Error::StdIoError(e.to_string()))?
            .replace("\r\n", "\n");
        let updated_markdown =
            self.update_markdown_contents(&original_markdown, attribute_registry_base_url)?;
        if !dry_run {
            fs::write(file, updated_markdown).map_err(|e| Error::StdIoError(e.to_string()))?;
            Ok(())
        } else if original_markdown != updated_markdown {
            Err(Error::MarkdownIsNotEqual {
                original: original_markdown,
                updated: updated_markdown,
            })
        } else {
            Ok(())
        }
    }

    /// Update the contents of a markdown string.
    ///
    /// contents: The contents of the markdown.
    /// attribute_registry_base_url: Legacy mechanism to pass parameters to the snippet templates.
    /// Returns: the updated markdown or an error.
    fn update_markdown_contents(
        &self,
        contents: &str,
        attribute_registry_base_url: Option<&str>,
    ) -> Result<String, Error> {
        let mut result = String::new();
        let mut snippet_context: Option<SnippetType> = None;
        for line in contents.lines() {
            match snippet_context {
                Some(SnippetType::Semconv) => {
                    if parser::is_semconv_trailer(line) {
                        result.push_str(line);
                        result.push('\n');
                        snippet_context = None;
                    }
                }
                Some(SnippetType::Weaver) => {
                    if parser::is_weaver_trailer(line) {
                        result.push_str(line);
                        result.push('\n');
                        snippet_context = None;
                    }
                }
                None => {
                    // Always push this line.
                    result.push_str(line);
                    // TODO - don't do this on last line.
                    result.push('\n');
                    // Check to see if line matches snippet request.
                    // If so, generate the snippet and continue.
                    if parser::is_markdown_snippet_directive(line) {
                        snippet_context = Some(SnippetType::Semconv);
                        let arg = parser::parse_markdown_snippet_directive(line)?;
                        let snippet =
                            self.generate_markdown_snippet(arg, attribute_registry_base_url)?;
                        result.push_str(&snippet);
                    } else if parser::is_weaver_directive(line) {
                        snippet_context = Some(SnippetType::Weaver);
                        let arg = parser::parse_weaver_snippet_directive(line)?;
                        let snippet = self.generate_weaver_snippet(arg)?;
                        result.push_str(&snippet);
                    }
                }
            }
        }
        Ok(result)
    }

    /// Generates a markdown snippet for a given parsed argument.
    // TODO - move registry base url into state of the struct...
    fn generate_markdown_snippet(
        &self,
        args: GenerateMarkdownArgs,
        attribute_registry_base_url: Option<&str>,
    ) -> Result<String, Error>;

    /// Generates a snippet for a given parsed weaver command.
    fn generate_weaver_snippet(&self, args: WeaverGenerateMarkdownArgs) -> Result<String, Error>;
}

/// Replace exact semconv markers with pre-rendered snippets, preserving bytes outside their bodies.
pub fn replace_static_snippets(
    contents: &str,
    snippets: &BTreeMap<String, String>,
) -> Result<String, Error> {
    replace_static_snippets_with_mode(contents, snippets, StaticMarkerMode::Semconv)
}

/// Fill stock package span markers using pre-rendered CUE bodies.
///
/// This accepts only a single exact span selection, not arbitrary jq or custom templates.
pub fn replace_static_otel_span_snippets(
    contents: &str,
    snippets: &BTreeMap<String, String>,
) -> Result<String, Error> {
    replace_static_snippets_with_mode(contents, snippets, StaticMarkerMode::OtelSpan)
}

/// Fill exact stock event markers from pre-rendered active CUE event bodies.
///
/// A known deprecated ID is distinguished from an unknown ID.
pub fn replace_static_otel_event_snippets(
    contents: &str,
    snippets: &BTreeMap<String, String>,
    deprecated_events: &BTreeSet<String>,
) -> Result<String, Error> {
    replace_static_snippets_with_mode(
        contents,
        snippets,
        StaticMarkerMode::OtelEvent(deprecated_events),
    )
}

/// Fill exact stock entity markers from pre-rendered CUE bodies.
pub fn replace_static_otel_entity_snippets(
    contents: &str,
    snippets: &BTreeMap<String, String>,
) -> Result<String, Error> {
    replace_static_snippets_with_mode(contents, snippets, StaticMarkerMode::OtelEntity)
}

/// Fill exact stock signal markers from kind-qualified pre-rendered CUE bodies.
pub fn replace_static_otel_signal_snippets(
    contents: &str,
    snippets: &BTreeMap<String, String>,
    deprecated_events: &BTreeSet<String>,
) -> Result<String, Error> {
    replace_static_snippets_with_mode(
        contents,
        snippets,
        StaticMarkerMode::OtelSignals(deprecated_events),
    )
}

#[derive(Clone, Copy)]
enum StaticMarkerMode<'a> {
    Semconv,
    OtelSpan,
    OtelEvent(&'a BTreeSet<String>),
    OtelEntity,
    OtelSignals(&'a BTreeSet<String>),
}

fn replace_static_snippets_with_mode(
    contents: &str,
    snippets: &BTreeMap<String, String>,
    mode: StaticMarkerMode<'_>,
) -> Result<String, Error> {
    fn reserved_marker(line: &str) -> Option<&str> {
        let comment = line.trim_start().strip_prefix("<!--")?;
        let keyword = comment
            .trim_start()
            .split(|c: char| c.is_whitespace() || c == '-')
            .next()?;
        matches!(keyword, "semconv" | "endsemconv" | "weaver" | "endweaver").then_some(keyword)
    }

    let mut result = String::with_capacity(contents.len());
    let mut opening = None;
    for line in contents.split_inclusive('\n') {
        let text = line.trim_end_matches(['\r', '\n']);
        let marker = reserved_marker(text);
        let invalid = || Error::InvalidSnippetHeader {
            header: text.to_owned(),
        };
        if opening.is_some() {
            let closes = match (mode, marker) {
                (StaticMarkerMode::Semconv, Some("endsemconv")) => parser::is_semconv_trailer(text),
                (
                    StaticMarkerMode::OtelSpan
                    | StaticMarkerMode::OtelEvent(_)
                    | StaticMarkerMode::OtelEntity
                    | StaticMarkerMode::OtelSignals(_),
                    Some("endweaver"),
                ) => parser::is_weaver_trailer(text),
                _ => false,
            };
            if closes {
                result.push_str(line);
                opening = None;
            } else if marker.is_some() {
                return Err(invalid());
            }
            continue;
        }
        result.push_str(line);
        let id = match (mode, marker) {
            (StaticMarkerMode::Semconv, Some("semconv")) => {
                let args = parser::parse_markdown_snippet_directive(text)?;
                if !args.args.is_empty() {
                    return Err(invalid());
                }
                args.id
            }
            (
                StaticMarkerMode::OtelSpan
                | StaticMarkerMode::OtelEvent(_)
                | StaticMarkerMode::OtelEntity
                | StaticMarkerMode::OtelSignals(_),
                Some("weaver"),
            ) => {
                let args = parser::parse_weaver_snippet_directive(text)?;
                if args.template.is_some() {
                    return Err(invalid());
                }
                if let StaticMarkerMode::OtelSignals(deprecated_events) = mode {
                    let (kind, id) = [
                        ("span", parser::parse_exact_otel_span_query(&args.query)),
                        ("metric", parser::parse_exact_otel_metric_query(&args.query)),
                        ("event", parser::parse_exact_otel_event_query(&args.query)),
                        ("entity", parser::parse_exact_otel_entity_query(&args.query)),
                        (
                            "attribute_group",
                            parser::parse_exact_otel_attribute_group_query(&args.query),
                        ),
                    ]
                    .into_iter()
                    .find_map(|(kind, id)| Some((kind, id?)))
                    .ok_or_else(invalid)?;
                    let qualified = format!("{kind}:{id}");
                    if kind == "event"
                        && !snippets.contains_key(&qualified)
                        && deprecated_events.contains(id)
                    {
                        return Err(Error::DeprecatedEventSnippet { id: id.to_owned() });
                    }
                    qualified
                } else {
                    let id = match mode {
                        StaticMarkerMode::OtelEvent(_) => {
                            parser::parse_exact_otel_event_query(&args.query)
                        }
                        StaticMarkerMode::OtelEntity => {
                            parser::parse_exact_otel_entity_query(&args.query)
                        }
                        StaticMarkerMode::OtelSpan => {
                            parser::parse_exact_otel_span_query(&args.query)
                        }
                        StaticMarkerMode::Semconv | StaticMarkerMode::OtelSignals(_) => None,
                    }
                    .ok_or_else(invalid)?;
                    if let StaticMarkerMode::OtelEvent(deprecated_events) = mode {
                        if !snippets.contains_key(id) && deprecated_events.contains(id) {
                            return Err(Error::DeprecatedEventSnippet { id: id.to_owned() });
                        }
                    }
                    id.to_owned()
                }
            }
            (_, Some(_)) => return Err(invalid()),
            (_, None) => continue,
        };
        let snippet = snippets.get(&id).ok_or(Error::GroupNotFound { id })?;
        if !snippet.ends_with('\n') || snippet.lines().any(|line| reserved_marker(line).is_some()) {
            return Err(invalid());
        }
        if line.ends_with("\r\n") {
            result.push_str(&snippet.replace('\n', "\r\n"));
        } else {
            result.push_str(snippet);
        }
        opening = Some(text);
    }
    if let Some(header) = opening {
        return Err(match mode {
            StaticMarkerMode::Semconv => Error::UnclosedSemconvSnippet {
                header: header.to_owned(),
            },
            StaticMarkerMode::OtelSpan
            | StaticMarkerMode::OtelEvent(_)
            | StaticMarkerMode::OtelEntity
            | StaticMarkerMode::OtelSignals(_) => Error::InvalidSnippetHeader {
                header: header.to_owned(),
            },
        });
    }
    Ok(result)
}

/// Our error supports WeaverError's error combination capabilities.
impl WeaverError<Error> for Error {
    fn compound(errors: Vec<Error>) -> Error {
        Self::CompoundError(
            errors
                .into_iter()
                .flat_map(|e| match e {
                    Self::CompoundError(errors) => errors,
                    e => vec![e],
                })
                .collect(),
        )
    }
}

/// Converts our error into DiagnostMessages.
impl From<Error> for DiagnosticMessages {
    fn from(error: Error) -> Self {
        match error {
            Error::CompoundError(errors) => DiagnosticMessages::new(
                errors
                    .into_iter()
                    .flat_map(|e| {
                        let diag_msgs: DiagnosticMessages = e.into();
                        diag_msgs.into_inner()
                    })
                    .collect(),
            ),
            Error::SemconvError(e) => e.into(),
            Error::ResolverError(e) => e.into(),
            Error::ForgeError(e) => e.into(),
            _ => DiagnosticMessages::new(vec![DiagnosticMessage::new(error)]),
        }
    }
}

/// Converts format errors to io errors.
impl From<fmt::Error> for Error {
    fn from(e: fmt::Error) -> Self {
        Error::StdIoError(e.to_string())
    }
}
