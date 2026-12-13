// SPDX-License-Identifier: Apache-2.0

//! Fail-closed local YAML directory source adapters.

use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

use super::PolicyArgs;
use crate::registry::cue::{
    cue_error, import_yaml_documents_with, reject_ambiguous_cue_yaml_numbers, strict_yaml_preflight,
    CueExecutable, CueRegistry,
};
use weaver_common::diagnostic::DiagnosticMessages;
use weaver_config::WeaverConfig;
use weaver_semconv::v2::manifest::DEFINITION_MANIFEST_FILE_FORMAT;

pub(in crate::registry) mod diagnostic_pilot;
mod tree;

const SOURCE_POLICY: &str = "registry-policy.cue";
const MAX_DEFINITIONS: usize = 32;
const DIRECTORY_MANIFEST: (&str, &str) = (
    "directory_manifest.cue",
    include_str!("../../cue-native/directory-manifest.cue"),
);

/// Whether effective host options are outside the local CUE adapter's scope.
pub(super) fn unsupported_local_options(policy_args: &PolicyArgs,
    registry: &weaver_config::EffectiveRegistryConfig,
    policy: &weaver_config::EffectivePolicyConfig,
    resolve: &weaver_config::EffectiveResolveConfig,
    cfg: Option<&WeaverConfig>,
) -> bool {
    registry.follow_symlinks
        || registry.include_unreferenced
        || policy.display_policy_coverage
        || policy_args.policy_timeout.is_some()
        || !policy.finding_filters.is_empty()
        || !resolve.schema_url_overrides.is_empty()
        || cfg.is_some_and(|cfg| {
            cfg.policy.paths.is_some()
                || cfg.policy.timeout.is_some()
                || cfg.policy.finding_filters.is_some()
        })
}

/// Consume a flat directory in which every entry is accounted for. Never open
/// a registry archive, use an external resolver, or fall back to Rego here.
pub(super) fn check(
    path: &Path,
    authoring_policy: Option<&Path>,
) -> Result<Option<DiagnosticMessages>, DiagnosticMessages> {
    let (registry, mut warnings) = snapshot_local(path, false, authoring_policy, &[])?;
    if let Some(extra) = registry.validate()? {
        warnings.extend(extra);
    }
    Ok(Some(warnings))
}

/// Snapshot and type-check a flat local V2 input without publishing artifacts.
pub(super) fn snapshot_local(
    path: &Path,
    require_manifest: bool,
    authoring_policy: Option<&Path>,
    projections: &[(&str, &str)],
) -> Result<(CueRegistry, DiagnosticMessages), DiagnosticMessages> {
    snapshot_local_with_policy(path, require_manifest, authoring_policy, projections, None)
}

/// Snapshot a directory only if no directory policy is present.
pub(super) fn snapshot_local_without_policy(
    path: &Path,
) -> Result<(CueRegistry, DiagnosticMessages), DiagnosticMessages> {
    snapshot_local_impl(path, false, None, &[], LocalV2Purpose::Markdown)
}

pub(super) fn snapshot_local_for_emit(
    path: &Path,
) -> Result<(CueRegistry, DiagnosticMessages), DiagnosticMessages> {
    snapshot_local_with_policy(path, true, None, &[], Some("local CUE emit"))
}

pub(super) fn snapshot_local_for_stats(
    path: &Path,
    projections: &[(&str, &str)],
) -> Result<(CueRegistry, DiagnosticMessages), DiagnosticMessages> {
    snapshot_local_for_stats_with(path, projections, &CueExecutable::Ambient)
}

pub(super) fn snapshot_local_for_stats_with(
    path: &Path,
    projections: &[(&str, &str)],
    executable: &CueExecutable,
) -> Result<(CueRegistry, DiagnosticMessages), DiagnosticMessages> {
    let mut contract = projections.to_vec();
    contract.push((
        "stats_manifest_source.cue",
        include_str!("../../cue-native/stats-manifest-source.cue"),
    ));
    snapshot_local_impl(
        path,
        true,
        None,
        &contract,
        LocalV2Purpose::Stats(executable),
    )
}

pub(super) fn snapshot_local_with_policy(
    path: &Path,
    require_manifest: bool,
    authoring_policy: Option<&Path>,
    projections: &[(&str, &str)],
    no_directory_policy_for: Option<&str>,
) -> Result<(CueRegistry, DiagnosticMessages), DiagnosticMessages> {
    snapshot_local_impl(
        path,
        require_manifest,
        authoring_policy,
        projections,
        LocalV2Purpose::Existing(no_directory_policy_for),
    )
}

#[derive(Clone, Copy)]
enum LocalV2Purpose<'a> {
    Existing(Option<&'a str>),
    Markdown,
    Stats(&'a CueExecutable),
}

impl<'a> LocalV2Purpose<'a> {
    fn sidecar_denial(self) -> Option<&'a str> {
        match self {
            Self::Existing(denial) => denial,
            Self::Markdown => Some("local CUE Markdown"),
            Self::Stats(_) => Some("local CUE stats"),
        }
    }
}

fn snapshot_local_impl(
    path: &Path,
    require_manifest: bool,
    authoring_policy: Option<&Path>,
    projections: &[(&str, &str)],
    purpose: LocalV2Purpose<'_>,
) -> Result<(CueRegistry, DiagnosticMessages), DiagnosticMessages> {
    let LocalDirectory {
        models,
        manifest,
        policy,
    } = scan(
        path,
        require_manifest,
        matches!(purpose, LocalV2Purpose::Existing(None)) && authoring_policy.is_none(),
    )?;
    if let Some(consumer) = purpose.sidecar_denial().filter(|_| policy.is_some()) {
        return Err(cue_error(format!(
            "{consumer} does not accept a registry-policy.cue sidecar",
        )));
    }
    require_models(&models, "V2")?;
    if require_manifest && manifest.is_none() {
        return Err(super::Error::PackagingRequiresManifest {
            registry: path.display().to_string(),
        }
        .into());
    }
    let stage = tempfile::tempdir().map_err(cue_error)?;
    let temp = stage.path();
    let executable = match purpose {
        LocalV2Purpose::Stats(executable) => executable,
        _ => &CueExecutable::Ambient,
    };
    let mut inputs = decode_models(temp, &models, "_directoryDefinitions", executable)?;
    if let Some(manifest) = manifest.as_deref() {
        inputs.push(decode_manifest(temp, manifest, executable)?);
    }
    if let Some(authoring_policy) = authoring_policy {
        super::cue_authoring_policy::check(temp, &inputs, path, authoring_policy)?;
    }
    let data_policy = policy
        .as_deref()
        .map(|file| isolate_policy(temp, file))
        .transpose()?;
    let mut contract = vec![
        (
            "import_v2.cue",
            include_str!("../../cue-native/import-v2.cue"),
        ),
        (
            "directory_check.cue",
            include_str!("../../cue-native/directory-check.cue"),
        ),
        DIRECTORY_MANIFEST,
    ];
    contract.extend_from_slice(projections);
    let mut registry = match purpose {
        LocalV2Purpose::Markdown => {
            // The closed source and manifest cannot declare selectors.
            // Whole-input vet still checks both schemas.
            CueRegistry::snapshot_closed_markdown_directory(&inputs, &contract)?
        }
        LocalV2Purpose::Stats(executable) => {
            CueRegistry::snapshot_local_stats(&inputs, &contract, executable)?
        }
        LocalV2Purpose::Existing(_) => {
            CueRegistry::snapshot(&inputs, data_policy.as_deref(), &contract)?
        }
    };
    if let Some(policy) = policy {
        registry.set_policy_provenance(policy);
    }
    // Keep the stock warning and its authored path on successful V2 loads.
    let mut warnings = manifest_warnings(&registry, manifest)?;
    for (_, model) in models {
        warnings.extend(DiagnosticMessages::from(
            weaver_resolver::Error::FailToResolveDefinition(
                weaver_semconv::Error::UnstableFileFormat {
                    file_format: "definition/2".to_owned(),
                    provenance: model.display().to_string(),
                },
            ),
        ));
    }
    Ok((registry, warnings))
}

/// Normalize local V1 source and check the resulting canonical model.
pub(super) fn check_v1(
    path: &Path,
    recursive: bool,
) -> Result<Option<DiagnosticMessages>, DiagnosticMessages> {
    let (snapshot, _) = snapshot_local_v1(path, V1DirectoryIntent::ValidateOnly, recursive, &[])?;
    snapshot.validate()
}

/// Check and emit an archive from the exact source snapshot, not the live root.
pub(super) fn archive_v1(
    path: &Path,
    recursive: bool,
) -> Result<(Vec<u8>, Option<DiagnosticMessages>), DiagnosticMessages> {
    let (snapshot, _) = snapshot_local_v1(path, V1DirectoryIntent::ArchiveSource, recursive, &[])?;
    let warnings = snapshot.validate()?;
    let bytes = snapshot.export_raw("v1SourceArchive", "json")?;
    Ok((bytes, warnings))
}

/// The authority boundary for a local V1 handoff.
#[derive(Clone, Copy)]
pub(super) enum V1DirectoryIntent {
    ValidateOnly,
    ArchiveSource,
    PublishWireOnly,
}

/// Normalize local V1 data before using the shared canonical snapshot.
pub(super) fn snapshot_local_v1(
    path: &Path,
    intent: V1DirectoryIntent,
    recursive: bool,
    projections: &[(&str, &str)],
) -> Result<(CueRegistry, DiagnosticMessages), DiagnosticMessages> {
    let LocalDirectory {
        models,
        manifest,
        policy,
    } = if recursive {
        tree::scan(path)?
    } else {
        scan(path, false, false)?
    };
    require_models(&models, "V1")?;
    match intent {
        V1DirectoryIntent::ValidateOnly | V1DirectoryIntent::ArchiveSource
            if policy.is_some() || manifest.is_some() =>
        {
            return Err(cue_error(
                "CUE V1 directory check does not accept a manifest or policy sidecar",
            ));
        }
        V1DirectoryIntent::PublishWireOnly if policy.is_some() => {
            return Err(cue_error(
                "CUE V1 directory publication does not accept a policy sidecar",
            ));
        }
        V1DirectoryIntent::PublishWireOnly if manifest.is_none() => {
            return Err(super::Error::PackagingRequiresManifest {
                registry: path.display().to_string(),
            }
            .into());
        }
        _ => {}
    }
    let stage = tempfile::tempdir().map_err(cue_error)?;
    let temp = stage.path();
    let inputs = decode_models(
        temp,
        &models,
        "_legacyDirectoryDocuments",
        &CueExecutable::Ambient,
    )?;
    let staged = normalize_v1(temp, &models, &inputs, intent)?;
    let mut snapshots = vec![staged];
    if let Some(manifest) = manifest.as_deref() {
        snapshots.push(decode_manifest(temp, manifest, &CueExecutable::Ambient)?);
    }
    let mut contract = vec![
        (
            "import_v2.cue",
            include_str!("../../cue-native/import-v2.cue"),
        ),
        (
            "mixed_result.cue",
            include_str!("../../cue-native/import-mixed-result.cue"),
        ),
        DIRECTORY_MANIFEST,
    ];
    contract.extend_from_slice(projections);
    if matches!(intent, V1DirectoryIntent::ArchiveSource) {
        snapshots.push(freeze_v1_archive_inputs(temp, &models)?);
        contract.push((
            "directory_source_archive.cue",
            include_str!("../../cue-native/v1-directory-source-archive.cue"),
        ));
    }
    let snapshot = CueRegistry::snapshot(&snapshots, None, &contract)?;
    let warnings = manifest_warnings(&snapshot, manifest)?;
    Ok((snapshot, warnings))
}

fn manifest_warnings(
    snapshot: &CueRegistry,
    manifest_path: Option<PathBuf>,
) -> Result<DiagnosticMessages, DiagnosticMessages> {
    let Some(path) = manifest_path else {
        return Ok(DiagnosticMessages::empty());
    };
    if snapshot.export::<bool>(
        "(#DirectoryManifestFormat & {documents: _directoryManifests}).needs_format_warning",
    )? {
        return Ok(DiagnosticMessages::from(
            weaver_semconv::Error::MissingManifestFileFormat {
                path,
                expected_format: DEFINITION_MANIFEST_FILE_FORMAT.to_owned(),
            },
        ));
    }
    Ok(DiagnosticMessages::empty())
}

fn decode_manifest(
    temp: &Path,
    manifest: &Path,
    executable: &CueExecutable,
) -> Result<PathBuf, DiagnosticMessages> {
    decode_yaml_with(
        temp,
        manifest,
        "manifest",
        &["_directoryManifests"],
        executable,
    )
}

struct LocalDirectory {
    models: Vec<(String, PathBuf)>,
    manifest: Option<PathBuf>,
    policy: Option<PathBuf>,
}

fn scan(
    path: &Path,
    require_manifest: bool,
    ordinary_v2: bool,
) -> Result<LocalDirectory, DiagnosticMessages> {
    let mut models = Vec::new();
    let mut manifest = None;
    let mut policy = None;
    if !fs::symlink_metadata(path).map_err(cue_error)?.is_dir() {
        return Err(cue_error("local directory check requires a real directory"));
    }
    let mut entries = fs::read_dir(path)
        .map_err(cue_error)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(cue_error)?;
    entries.sort_by_key(fs::DirEntry::file_name);
    for entry in entries {
        let filename = entry.file_name();
        let kind = entry.file_type().map_err(cue_error)?;
        let candidate = entry.path();
        if !kind.is_file() {
            return Err(cue_error(format!(
                "directory check requires regular files; unsupported entry {}",
                candidate.display()
            )));
        }
        let slot = match filename.to_str() {
            // The regular-file guard above still rejects links and directories.
            Some("README.md") if ordinary_v2 => continue,
            Some(SOURCE_POLICY) => &mut policy,
            Some("manifest.yaml") => &mut manifest,
            // Sorted names put the regular canonical manifest first. Stock
            // never decodes the legacy file when that canonical entry exists.
            Some("registry_manifest.yaml") if ordinary_v2 && manifest.is_some() => continue,
            // Stock treats other YAML names as definition files in ordinary V2 directories.
            Some("manifest.yml") if !ordinary_v2 => &mut manifest,
            Some(name) if name.ends_with(".rego") => {
                if require_manifest {
                    return Err(
                        crate::weaver::Error::from(weaver_checker::Error::RegoUnavailable).into(),
                    );
                }
                return Err(cue_error(format!(
                    "directory check cannot evaluate a legacy Rego policy: {}",
                    candidate.display()
                )));
            }
            Some(name) if name.ends_with(".yaml") || name.ends_with(".yml") => {
                models.push((name.to_owned(), candidate));
                continue;
            }
            _ => {
                return Err(cue_error(format!(
                    "unsupported local directory check entry: {}",
                    candidate.display()
                )));
            }
        };
        if slot.replace(candidate).is_some() {
            return Err(cue_error(
                "directory check supports at most one manifest and one CUE policy",
            ));
        }
    }
    Ok(LocalDirectory {
        models,
        manifest,
        policy,
    })
}

fn require_models(models: &[(String, PathBuf)], version: &str) -> Result<(), DiagnosticMessages> {
    if models.is_empty() || models.len() > MAX_DEFINITIONS {
        return Err(cue_error(format!(
            "directory check requires 1 to {MAX_DEFINITIONS} authored {version} definition files"
        )));
    }
    Ok(())
}

fn decode_models(
    temp: &Path,
    models: &[(String, PathBuf)],
    label: &str,
    executable: &CueExecutable,
) -> Result<Vec<PathBuf>, DiagnosticMessages> {
    models
        .iter()
        .enumerate()
        .map(|(index, (name, model))| {
            let basename = serde_json::to_string(name).map_err(cue_error)?;
            decode_yaml_with(
                temp,
                model,
                &format!("definition_{index}"),
                &[label, &basename],
                executable,
            )
        })
        .collect()
}

fn freeze_v1_archive_inputs(
    temp: &Path,
    models: &[(String, PathBuf)],
) -> Result<PathBuf, DiagnosticMessages> {
    // decode_models already ran strict preflight and captured these exact bytes.
    // Never read from caller-controlled source paths after validation begins.
    let mut remaining = 256 * 1024;
    let mut rows = BTreeMap::new();
    for (index, (key, path)) in models.iter().enumerate() {
        let frozen = temp.join(format!("definition_{index}.yaml"));
        let len = fs::metadata(&frozen).map_err(cue_error)?.len();
        if len > remaining {
            return Err(cue_error(
                "CUE V1 source archive exceeds 256 KiB of source bytes",
            ));
        }
        remaining -= len;
        let raw = fs::read_to_string(frozen).map_err(cue_error)?;
        if rows.insert(key, (path.to_string_lossy(), raw)).is_some() {
            return Err(cue_error(format!(
                "duplicate V1 source archive path: {key}"
            )));
        }
    }
    let archive_inputs = temp.join("archive_inputs.cue");
    let encoded = serde_json::to_string(&rows).map_err(cue_error)?;
    fs::write(
        &archive_inputs,
        format!("package registry\n_v1ArchiveInputs: {encoded}\n"),
    )
    .map_err(cue_error)?;
    Ok(archive_inputs)
}

fn normalize_v1(
    temp: &Path,
    models: &[(String, PathBuf)],
    inputs: &[PathBuf],
    intent: V1DirectoryIntent,
) -> Result<PathBuf, DiagnosticMessages> {
    let mut contract = vec![];
    for (name, content) in [
        (
            "legacy_registry.cue",
            include_str!("../../cue-native/registry.cue"),
        ),
        (
            "legacy_import.cue",
            include_str!("../../cue-native/import-mixed.cue"),
        ),
        (
            "legacy_directory.cue",
            include_str!("../../cue-native/directory-legacy-stage.cue"),
        ),
    ] {
        let destination = temp.join(name);
        fs::write(&destination, content).map_err(cue_error)?;
        contract.push(destination);
    }
    let paths = models
        .iter()
        .map(|(name, path)| (name, path.to_string_lossy()))
        .collect::<BTreeMap<_, _>>();
    let paths = serde_json::to_string(&paths).map_err(cue_error)?;
    // Match transport intent directly. The presence of a manifest cannot turn
    // an ephemeral authored snapshot into a published source sidecar.
    let wire_only_publication = matches!(intent, V1DirectoryIntent::PublishWireOnly);
    let map = temp.join("source_paths.cue");
    fs::write(
        &map,
        format!(
            "package registry\n_legacyDirectoryPaths: {paths}\n_mixedDirectoryWireOnlyPublication: {wire_only_publication}\n"
        ),
    )
    .map_err(cue_error)?;
    contract.push(map);

    // Materialize the validation barrier before any canonical projection.
    let bytes = run(
        temp,
        Command::new("cue")
            .args(["export", "--out", "json", "-e", "localLegacyStage"])
            .args(&contract)
            .args(inputs),
        "could not normalize authored V1 definitions",
    )?;
    let data = temp.join("legacy_stage.json");
    fs::write(&data, bytes).map_err(cue_error)?;
    let output = temp.join("legacy_stage.cue");
    let _ = run(
        temp,
        Command::new("cue")
            .args(["import", "-p", "registry", "-l", "mixedStage:"])
            .arg(data)
            .arg("-o")
            .arg(&output),
        "could not stage normalized V1 definitions",
    )?;
    Ok(output)
}

pub(super) fn decode_yaml(
    temp: &Path,
    path: &Path,
    stem: &str,
    labels: &[&str],
) -> Result<PathBuf, DiagnosticMessages> {
    decode_yaml_with(temp, path, stem, labels, &CueExecutable::Ambient)
}

fn decode_yaml_with(
    temp: &Path,
    path: &Path,
    stem: &str,
    labels: &[&str],
    executable: &CueExecutable,
) -> Result<PathBuf, DiagnosticMessages> {
    let bytes = fs::read(path).map_err(|err| cue_error(format!("{}: {err}", path.display())))?;
    // Only a key/tag preflight; CUE receives the original file bytes, not
    // a serde round trip that could change numeric or authored values.
    let _ = strict_yaml_preflight(&bytes)
        .map_err(|err| cue_error(format!("{}: {err}", path.display())))?;
    reject_ambiguous_cue_yaml_numbers(&bytes)
        .map_err(|err| cue_error(format!("{}: {err}", path.display())))?;
    let source = temp.join(format!("{stem}.yaml"));
    let output = temp.join(format!("{stem}.cue"));
    fs::write(&source, bytes).map_err(cue_error)?;
    let _ = run(
        temp,
        &mut import_yaml_documents_with(executable, &source, &output, labels),
        &format!("could not decode directory YAML {}", path.display()),
    )?;
    Ok(output)
}

fn isolate_policy(temp: &Path, policy: &Path) -> Result<PathBuf, DiagnosticMessages> {
    let source = temp.join(SOURCE_POLICY);
    let _ = fs::copy(policy, &source).map_err(cue_error)?;
    // Evaluate the local policy independently: it can define CUE helpers but
    // cannot unify additional data into the canonical registry. The complete
    // exported package must consist only of concrete packagePolicy data.
    let encoded = run(
        temp,
        Command::new("cue")
            .args(["export", "--out", "json"])
            .arg(source),
        "could not evaluate directory CUE policy",
    )?;
    let fields: serde_json::Map<String, serde_json::Value> =
        serde_json::from_slice(&encoded).map_err(cue_error)?;
    if fields.len() != 1
        || !fields
            .get("packagePolicy")
            .is_some_and(serde_json::Value::is_object)
    {
        return Err(cue_error(
            "directory CUE policy must export only a packagePolicy object",
        ));
    }
    let output = temp.join("isolated_policy.cue");
    let body = String::from_utf8(encoded).map_err(cue_error)?;
    fs::write(&output, format!("package registry\n{body}\n")).map_err(cue_error)?;
    Ok(output)
}

pub(super) fn run(
    temp: &Path,
    command: &mut Command,
    what: &str,
) -> Result<Vec<u8>, DiagnosticMessages> {
    let process = command
        .current_dir(temp)
        .env("CUE_REGISTRY", "none")
        .env("CUE_CACHE_DIR", temp.join("cue-cache"))
        .output()
        .map_err(|err| cue_error(format!("{what}: {err}")))?;
    if !process.status.success() {
        return Err(cue_error(format!(
            "{what} ({}): {}",
            process.status,
            String::from_utf8_lossy(&process.stderr).trim()
        )));
    }
    Ok(process.stdout)
}
