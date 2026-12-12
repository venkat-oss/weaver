// SPDX-License-Identifier: Apache-2.0

//! Replace discovery of one pinned, already-active legacy policy.

use crate::{registry::cue::cue_error, ExitDirectives};
use std::path::Path;
use weaver_common::diagnostic::DiagnosticMessages;

#[cfg(not(target_os = "linux"))]
pub(super) fn check(_: &Path) -> Result<ExitDirectives, DiagnosticMessages> {
    Err(cue_error("local metric brief policy requires Linux"))
}

#[cfg(target_os = "linux")]
pub(super) fn check(path: &Path) -> Result<ExitDirectives, DiagnosticMessages> {
    use super::fixed_profile::input::{pin_regular_at, read_pinned};
    use crate::registry::cue::{policy_findings, strict_yaml_preflight, CueRegistry};
    use rustix::fs::{fstat, openat2, Dir, Mode, OFlags, ResolveFlags, CWD};
    use sha2::{Digest, Sha256};
    use weaver_checker::PolicyFinding;

    const REGO: &str = "metric_brief_format.rego";
    const MANIFEST: &str = "manifest.yaml";
    const MODEL: &str = "model.yaml";
    const PIN: &str = "c3fc2444912c2dca55e7e6ea9fa5866be9f9f461fc93b37b8d128b65f8b6c1c2";
    if env!("WEAVER_EMBEDDED_HELPER_DIGEST")
        != "a4cd5f818f34382d0fec7d0c2195821b6e9f7f97a80a9f6c434fb83e0ad0e71a"
    {
        return Err(cue_error(
            "local metric brief policy requires the qualified Rego helper asset",
        ));
    }
    if !path.is_absolute() {
        return Err(cue_error(
            "local metric brief policy requires an absolute local registry path",
        ));
    }
    let dir = openat2(
        CWD,
        path,
        OFlags::RDONLY | OFlags::DIRECTORY | OFlags::CLOEXEC,
        Mode::empty(),
        ResolveFlags::NO_SYMLINKS | ResolveFlags::NO_MAGICLINKS,
    )
    .map_err(cue_error)?;
    let before = fstat(&dir).map_err(cue_error)?;
    // Compare the exact discovered tree, including when stock would pick up
    // extra Rego in a child folder. Never walk or open an extra path.
    let mut seen = [false; 3];
    for entry in Dir::read_from(&dir).map_err(cue_error)? {
        let entry = entry.map_err(cue_error)?;
        let key =
            match entry.file_name().to_bytes() {
                b"." | b".." => continue,
                b"manifest.yaml" => 0,
                b"model.yaml" => 1,
                b"metric_brief_format.rego" => 2,
                _ => return Err(cue_error(
                    "local metric brief policy requires exactly its three fixed directory entries",
                )),
            };
        if std::mem::replace(&mut seen[key], true) {
            return Err(cue_error(
                "local metric brief policy observed a duplicate entry",
            ));
        }
    }
    if seen != [true; 3] {
        return Err(cue_error(
            "local metric brief policy requires exactly its three fixed directory entries",
        ));
    }
    let read = |name| {
        pin_regular_at(&dir, Path::new(name))
            .and_then(read_pinned)
            .map_err(cue_error)
    };
    // The pinned Rego bytes authorize this one CUE rule. They are never
    // passed to CUE or a policy engine, including after a mismatch.
    if format!("{:x}", Sha256::digest(read(REGO)?.as_bytes())) != PIN {
        return Err(cue_error(
            "local metric brief policy asset does not match the reviewed Rego bytes",
        ));
    }
    let model = strict_yaml_preflight(read(MODEL)?.as_bytes()).map_err(cue_error)?;
    let manifest = strict_yaml_preflight(read(MANIFEST)?.as_bytes()).map_err(cue_error)?;
    let after = fstat(&dir).map_err(cue_error)?;
    if (
        before.st_mtime,
        before.st_mtime_nsec,
        before.st_ctime,
        before.st_ctime_nsec,
    ) != (
        after.st_mtime,
        after.st_mtime_nsec,
        after.st_ctime,
        after.st_ctime_nsec,
    ) {
        return Err(cue_error(
            "local metric brief directory changed during capture",
        ));
    }
    let encoded = format!(
        "package registry\n_directoryDefinitions: {{\"model.yaml\": [{}]}}\n_directoryManifests: [{}]\n",
        serde_json::to_string(&model).map_err(cue_error)?,
        serde_json::to_string(&manifest).map_err(cue_error)?,
    );
    let registry = CueRegistry::snapshot_offline(
        &[],
        None,
        &[
            ("model_input.cue", &encoded),
            (
                "import_v2.cue",
                include_str!("../../../cue-native/import-v2.cue"),
            ),
            (
                "directory_check.cue",
                include_str!("../../../cue-native/directory-check.cue"),
            ),
            (
                "directory_manifest.cue",
                include_str!("../../../cue-native/directory-manifest.cue"),
            ),
            (
                "package_policy.cue",
                include_str!("../../../cue-native/package-policy.cue"),
            ),
            (
                "brief_scope.cue",
                include_str!("../../../cue-native/profiles/local-metric-brief.cue"),
            ),
        ],
    )?;
    let _ = registry.validate()?;
    let findings: Vec<PolicyFinding> = registry.export("localMetricBriefFindings")?;

    // The validated source has one stamped manifest and all metrics declare
    // requirement_level; stock's single format warning precedes findings.
    let mut warnings = DiagnosticMessages::from(weaver_resolver::Error::FailToResolveDefinition(
        weaver_semconv::Error::UnstableFileFormat {
            file_format: "definition/2".to_owned(),
            provenance: path.join(MODEL).display().to_string(),
        },
    ));
    if !findings.is_empty() {
        warnings.extend(policy_findings(findings, &path.display().to_string()));
        return Err(warnings);
    }
    Ok(ExitDirectives {
        exit_code: 0,
        warnings: Some(warnings),
    })
}
