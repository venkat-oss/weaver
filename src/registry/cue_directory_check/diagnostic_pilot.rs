// SPDX-License-Identifier: Apache-2.0

//! Single-document requirement diagnostics for narrowly admitted CUE modes.

use super::{cue_error, snapshot_local_with_policy, DiagnosticMessages};
use serde::Deserialize;
#[cfg(test)]
use sha2::{Digest, Sha256};
use std::path::{Component, Path};
#[cfg(test)]
use std::{fs, path::PathBuf, process::Command};

pub(in crate::registry) const PROJECTION: (&str, &str) = (
    "check_requirement_warning_pilot.cue",
    include_str!("../../../cue-native/check-requirement-warning-pilot.cue"),
);

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct RequirementWarnings {
    file: String,
    missing: Vec<String>,
}

const EVENT_ADMISSION: (&str, &str) = (
    "local_event_check_admission.cue",
    include_str!("../../../cue-native/local-event-check-admission.cue"),
);

pub(in crate::registry) fn check_event_directory(
    path: &Path,
) -> Result<DiagnosticMessages, DiagnosticMessages> {
    // This explicit mode omits only the proven helper-only policy library.
    // If Weaver's embedded Rego changes, do not accidentally bypass a new
    // built-in deny rule; re-qualify the route and its oracle first.
    if env!("WEAVER_EMBEDDED_HELPER_DIGEST")
        != "a4cd5f818f34382d0fec7d0c2195821b6e9f7f97a80a9f6c434fb83e0ad0e71a"
    {
        return Err(cue_error(
            "CUE local event check requires the qualified embedded Rego helper library",
        ));
    }
    let (registry, warnings) = snapshot_local_with_policy(
        path,
        true,
        None,
        &[PROJECTION, EVENT_ADMISSION],
        Some("CUE local event check"),
    )?;
    let extra = registry.validate()?;
    attach_requirement_warnings(path, &registry, warnings, extra)
}

#[cfg(test)]
fn pilot(path: &Path) -> Result<DiagnosticMessages, DiagnosticMessages> {
    let (registry, warnings) = snapshot_local_with_policy(
        path,
        true,
        None,
        &[PROJECTION],
        Some("test-only local V2 check diagnostic pilot"),
    )?;

    // A failing resolver, invalid model or a real policy error returns here;
    // authored warning facts alone never authorize a successful result.
    let extra = registry.validate()?;
    attach_requirement_warnings(path, &registry, warnings, extra)
}

/// Called only after complete validation and command-specific preparation.
pub(in crate::registry) fn attach_requirement_warnings(
    path: &Path,
    registry: &super::CueRegistry,
    warnings: DiagnosticMessages,
    extra: Option<DiagnosticMessages>,
) -> Result<DiagnosticMessages, DiagnosticMessages> {
    let facts: RequirementWarnings = registry.export("checkRequirementWarningPilot")?;
    let mut components = Path::new(&facts.file).components();
    if !matches!(components.next(), Some(Component::Normal(name)) if name == std::ffi::OsStr::new(&facts.file))
        || components.next().is_some()
    {
        return Err(cue_error(
            "warning pilot requires a captured source basename",
        ));
    }
    let path_or_url = path
        .join(&facts.file)
        .display()
        .to_string()
        .replace('\\', "/");
    // Existing one-document source warning order is [manifest?, format].
    // Keep manifest first; insert this stock-typed warning before format.
    let mut before_format = warnings.into_inner();
    let format = before_format
        .pop()
        .ok_or_else(|| cue_error("warning pilot requires a single V2 format diagnostic"))?;
    let mut messages = DiagnosticMessages::new(before_format);
    for group_id in facts.missing {
        messages.extend(DiagnosticMessages::from(
            weaver_resolver::Error::FailToResolveDefinition(
                weaver_semconv::Error::MissingRequirementLevelWarning {
                    path_or_url: path_or_url.clone(),
                    group_id,
                },
            ),
        ));
    }
    messages.extend_from_vec(vec![format]);
    if let Some(extra) = extra {
        messages.extend(extra);
    }
    Ok(messages)
}

#[test]
#[ignore = "set WEAVER to absolute pinned Weaver 0.29.0 and put pinned CUE on PATH"]
fn one_authored_document_matches_stock_warning_payloads_after_native_success() {
    let stock = PathBuf::from(std::env::var_os("WEAVER").expect("set WEAVER"));
    assert!(stock.is_absolute());
    assert_eq!(
        format!(
            "{:x}",
            Sha256::digest(fs::read(&stock).expect("read Weaver"))
        ),
        "480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba"
    );
    let tmp = tempfile::tempdir().expect("isolated oracle");
    let config = tmp.path().join("empty.toml");
    fs::write(&config, "").unwrap();
    let source = tmp.path().join("authored");
    fs::create_dir(&source).unwrap();
    let manifest = source.join("manifest.yaml");
    let model = source.join("model.yaml");
    let header = "file_format: definition_manifest/2.0\n";
    let body = "schema_url: https://example.test/check-pilot/1.0.0\nstability: stable\n";
    let fixture = include_str!("../../../cue-native/testdata/events/model.yaml");
    let explicit = fixture.replacen(
        "  - name: app.completed\n",
        "  - name: app.completed\n    requirement_level: recommended\n",
        1,
    );
    assert_ne!(fixture, explicit);

    for (stamp, input) in [
        (header, fixture),
        ("", fixture),
        (header, explicit.as_str()),
    ] {
        fs::write(&manifest, format!("{stamp}{body}")).unwrap();
        fs::write(&model, input).unwrap();
        let output = Command::new(&stock)
            .args(["--quiet", "--config"])
            .arg(&config)
            .args(["registry", "check", "--v2", "-r"])
            .arg(&source)
            .args(["--diagnostic-format", "json"])
            .current_dir(tmp.path())
            .output()
            .expect("run pinned stock");
        assert!(
            output.status.success() && output.stdout.is_empty(),
            "{output:?}"
        );
        let expected: serde_json::Value = serde_json::from_slice(&output.stderr).unwrap();
        let actual = serde_json::to_value(pilot(&source).unwrap()).unwrap();
        assert_eq!(actual, expected); // Full payload incl. generated Miette message, warning severity, ANSI field and provenance.
        assert_eq!(fs::read_to_string(&model).unwrap(), input);
    }

    let missing_ref = fixture.replace("ref: app.status", "ref: app.absent");
    assert_ne!(fixture, missing_ref);
    fs::write(&model, &missing_ref).unwrap();
    let rejection = serde_json::to_value(pilot(&source).unwrap_err()).unwrap();
    let rejection = rejection.to_string();
    assert!(rejection.contains("app.absent"), "{rejection}");
    assert!(
        !rejection.contains("MissingRequirementLevelWarning"),
        "{rejection}"
    );

    fs::write(&model, fixture).unwrap();
    let policy = source.join("registry-policy.cue");
    fs::write(
        &policy,
        "package rules\npackagePolicy: metric_brief_period: true\n",
    )
    .unwrap();
    assert!(pilot(&source).unwrap_err().has_error());
    fs::remove_file(policy).unwrap();
    fs::write(source.join("second.yaml"), "file_format: definition/2\n").unwrap();
    assert!(pilot(&source).unwrap_err().has_error());
}
