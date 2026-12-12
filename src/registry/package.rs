// SPDX-License-Identifier: Apache-2.0

//! Package a semantic convention registry.

use std::fs;
use std::io::BufWriter;
use std::path::{Path, PathBuf};

use clap::Args;
use log::info;
use weaver_checker::FindingModifier;
use weaver_common::log_success;

use weaver_common::diagnostic::{DiagnosticMessage, DiagnosticMessages};
use weaver_semconv::registry_repo::RegistryRepo;
use weaver_semconv::v2::manifest::{PublicationRegistryManifest, RegistryManifest};

use crate::registry::cue::{cue_error, guard_cue_registry_with_finding_filters, CueRegistry};
use crate::registry::verify_dependencies::{
    staged_public_group_reexport_request, staged_publication_snapshot, StagedPublicationKind,
};
use crate::registry::{load_config, Error, PolicyArgs, RegistryArgs};
use crate::weaver::WeaverEngine;
use crate::{DiagnosticArgs, ExitDirectives};
use weaver_common::vdir::VirtualDirectoryLoader;
use weaver_common::vdir::VirtualDirectoryPath;
use weaver_config::{WeaverCommand, WeaverConfig};
use weaver_macros::weaver_command;

/// Package a resolved registry for publication (produces `resolved.yaml` and `manifest.yaml`).
#[weaver_command(section = "package")]
#[derive(Debug, Args, WeaverCommand)]
pub struct RegistryPackageArgs {
    /// Parameters to specify the semantic convention registry
    #[command(flatten)]
    #[shared(registry)]
    registry: RegistryArgs,

    /// Path to the directory where the package will be written.
    #[arg(short, long)]
    #[config(default = "output")]
    output: Option<PathBuf>,

    /// URI where the resolved registry artifact will eventually be published.
    /// This value is embedded in the publication manifest as `resolved_registry_uri`.
    #[arg(long, alias = "resolved-schema-uri")]
    #[config]
    resolved_registry_uri: Option<String>,

    /// Publish a flat local V1-authored directory through the V2 CUE model.
    /// Requires effective policy skipping and CUE on PATH.
    #[arg(long, conflicts_with_all = ["cue_file", "cue_policy_file", "staged_metric_request", "staged_span_request"])]
    cue_v1_directory: bool,

    /// Include bounded nested directories in explicit local V1 input.
    #[arg(long, requires = "cue_v1_directory")]
    cue_v1_recursive: bool,

    /// CUE registry source file (repeat for multiple files). Requires CUE on PATH
    /// and either a CUE policy file or effective policy skipping.
    #[arg(long, conflicts_with = "registry")]
    #[config]
    cue_file: Option<Vec<PathBuf>>,

    /// Publish one exact transitive metric from a local authored JSON request.
    /// Requires V2, CUE on PATH, and either policy skipping or --cue-policy-file.
    #[arg(long, conflicts_with_all = ["registry", "cue_file", "cue_v1_directory"])]
    #[config]
    staged_metric_request: Option<PathBuf>,

    /// Publish one exact span from a local authored staged dependency diamond.
    /// Requires V2, CUE on PATH, and either policy skipping or --cue-policy-file.
    #[arg(long, conflicts_with_all = ["registry", "cue_file", "staged_metric_request", "cue_v1_directory"])]
    #[config]
    staged_span_request: Option<PathBuf>,

    /// Publish one exact metric and span from a local authored staged diamond.
    /// Requires V2, CUE on PATH, and either policy skipping or --cue-policy-file.
    #[arg(long, conflicts_with_all = ["registry", "cue_file", "staged_metric_request", "staged_span_request", "cue_v1_directory"])]
    #[config]
    staged_paired_request: Option<PathBuf>,

    /// Publish bounded selectors or an exact public group from local staged packages.
    /// Requires V2, CUE on PATH, and policy skipping.
    #[arg(long, conflicts_with_all = ["registry", "cue_file", "cue_policy_file", "staged_metric_request", "staged_span_request", "staged_paired_request", "cue_v1_directory"])]
    #[config]
    staged_base_selectors_request: Option<PathBuf>,

    /// Publish one exact public attribute group through a staged re-export.
    /// Requires V2, CUE on PATH, and policy skipping.
    #[arg(long, conflicts_with_all = ["registry", "cue_file", "cue_policy_file", "staged_metric_request", "staged_span_request", "staged_paired_request", "staged_base_selectors_request", "cue_v1_directory"])]
    staged_group_reexport_request: Option<PathBuf>,

    /// Standalone CUE package policy. Cannot be combined with Rego policies or policy skipping.
    #[arg(long)]
    #[config]
    cue_policy_file: Option<PathBuf>,

    /// Policy parameters
    #[command(flatten)]
    #[shared(policy)]
    policy: PolicyArgs,

    /// Parameters to specify the diagnostic format.
    #[command(flatten)]
    #[shared(diagnostic)]
    pub diagnostic: DiagnosticArgs,
}

fn write_yaml(path: &Path, data: &impl serde::Serialize) -> Result<(), DiagnosticMessages> {
    let file = fs::File::create(path).map_err(|e| Error::OutputWrite {
        path: path.to_path_buf(),
        error: e.to_string(),
    })?;
    serde_saphyr::to_io_writer(&mut BufWriter::new(file), data).map_err(|e| {
        Error::OutputWrite {
            path: path.to_path_buf(),
            error: e.to_string(),
        }
    })?;
    Ok(())
}

#[derive(serde::Deserialize)]
struct CuePackage {
    manifest: String,
    resolved: String,
}

pub(super) const PACKAGE_PROJECTION: (&str, &str) =
    ("package.cue", include_str!("../../cue-native/package.cue"));
const DIRECTORY_PUBLICATION: (&str, &str) = (
    "directory_publication.cue",
    include_str!("../../cue-native/directory-publication.cue"),
);

pub(super) fn publication_uri(resolved_registry_uri: &str) -> Result<String, DiagnosticMessages> {
    let encoded_uri = serde_json::to_string(resolved_registry_uri).map_err(cue_error)?;
    Ok(format!(
        "package registry\n_resolvedRegistryURI: {encoded_uri}\n"
    ))
}

fn package_cue(
    files: &[PathBuf],
    policy: Option<&Path>,
    finding_modifier: Option<FindingModifier>,
    resolved_registry_uri: &str,
    output: &Path,
) -> Result<ExitDirectives, DiagnosticMessages> {
    let uri = publication_uri(resolved_registry_uri)?;
    let cue = CueRegistry::snapshot(
        files,
        policy,
        &[PACKAGE_PROJECTION, ("publication_uri.cue", &uri)],
    )?
    .with_policy_finding_modifier(finding_modifier);
    publish_cue(&cue, output, DiagnosticMessages::empty())
}

#[cfg(not(feature = "legacy-rego"))]
fn package_directory(
    path: &Path,
    resolved_registry_uri: &str,
    output: &Path,
) -> Result<ExitDirectives, DiagnosticMessages> {
    let uri = publication_uri(resolved_registry_uri)?;
    let (cue, warnings) = super::cue_directory_check::snapshot_local(
        path,
        true,
        None,
        &[
            PACKAGE_PROJECTION,
            ("publication_uri.cue", &uri),
            DIRECTORY_PUBLICATION,
        ],
    )?;
    publish_cue(&cue, output, warnings)
}

#[expect(
    clippy::create_dir,
    reason = "reserve a fresh output without overwriting"
)]
fn publish_cue(
    cue: &CueRegistry,
    output: &Path,
    mut warnings: DiagnosticMessages,
) -> Result<ExitDirectives, DiagnosticMessages> {
    if let Some(extra) = cue.validate()? {
        warnings.extend(extra);
    }
    let rendered: CuePackage = cue.export("publicationWire")?;

    if let Some(parent) = output.parent().filter(|p| !p.as_os_str().is_empty()) {
        fs::create_dir_all(parent).map_err(|e| Error::OutputWrite {
            path: parent.to_path_buf(),
            error: e.to_string(),
        })?;
    }
    fs::create_dir(output).map_err(|e| Error::OutputWrite {
        path: output.to_path_buf(),
        error: e.to_string(),
    })?;
    let manifest = output.join("manifest.yaml");
    let resolved = output.join("resolved.yaml");
    if let Err(error) = fs::write(&resolved, rendered.resolved)
        .and_then(|()| fs::write(&manifest, rendered.manifest))
    {
        let _ = fs::remove_file(&resolved);
        let _ = fs::remove_file(&manifest);
        let _ = fs::remove_dir(output);
        return Err(Error::OutputWrite {
            path: output.to_path_buf(),
            error: error.to_string(),
        }
        .into());
    }
    log_success(format!(
        "Registry packaged successfully to `{}`",
        output.display()
    ));
    Ok(ExitDirectives {
        exit_code: 0,
        warnings: (!warnings.is_empty()).then_some(warnings),
    })
}

/// Package a semantic convention registry.
pub(crate) fn command(
    args: &RegistryPackageArgs,
    cfg: Option<&WeaverConfig>,
    vdir_loader: &VirtualDirectoryLoader,
) -> Result<ExitDirectives, DiagnosticMessages> {
    let cmd_config = load_config(args, cfg)?;
    let output = cmd_config.config.output;
    if std::env::args()
        .any(|a| a == "--resolved-schema-uri" || a.starts_with("--resolved-schema-uri="))
    {
        log::warn!(
            "The `--resolved-schema-uri` flag is deprecated; use `--resolved-registry-uri` instead."
        );
    }
    let resolved_registry_uri = cmd_config.config.resolved_registry_uri.ok_or_else(|| {
        DiagnosticMessages::from(Error::Config {
            error: "resolved_registry_uri is required (set via --resolved-registry-uri or [package] config)".to_owned(),
        })
    })?;

    // we only support packaging v2 registries
    if !cmd_config.registry.v2 {
        return Err(Error::PackagingRequiresV2.into());
    }

    let unsupported_local_options = || {
        cmd_config.registry.follow_symlinks
            || cmd_config.registry.include_unreferenced
            || cmd_config.policy.display_policy_coverage
            || args.policy.policy_timeout.is_some()
            || !cmd_config.policy.finding_filters.is_empty()
            || !cmd_config.resolve.schema_url_overrides.is_empty()
            || cfg.is_some_and(|cfg| {
                cfg.policy.paths.is_some()
                    || cfg.policy.timeout.is_some()
                    || cfg.policy.finding_filters.is_some()
            })
    };
    if let Some(request) = &args.staged_group_reexport_request {
        if !cmd_config.policy.skip_policies
            || args.registry.registry.is_some()
            || cfg.is_some_and(|cfg| cfg.registry.path.is_some())
            || args.policy.policies.is_some()
            || !cmd_config.policy.policies.is_empty()
            || cmd_config.config.cue_file.is_some()
            || cmd_config.config.cue_policy_file.is_some()
            || cmd_config.config.staged_metric_request.is_some()
            || cmd_config.config.staged_span_request.is_some()
            || cmd_config.config.staged_paired_request.is_some()
            || cmd_config.config.staged_base_selectors_request.is_some()
            || unsupported_local_options()
        {
            return Err(cue_error(
                "staged group re-export requires policy skipping and no other source, registry, resolution, or policy options",
            ));
        }
        let (snapshot, warnings) =
            staged_public_group_reexport_request(request, &resolved_registry_uri)?;
        return publish_cue(&snapshot, &output, warnings);
    }
    if args.cue_v1_directory {
        let VirtualDirectoryPath::LocalFolder { path } = &cmd_config.registry.registry else {
            return Err(cue_error(
                "CUE V1 directory publication requires a flat local directory",
            ));
        };
        if !cmd_config.policy.skip_policies
            || args.policy.policies.is_some()
            || !cmd_config.policy.policies.is_empty()
            || cmd_config.config.cue_file.is_some()
            || cmd_config.config.cue_policy_file.is_some()
            || cmd_config.config.staged_metric_request.is_some()
            || cmd_config.config.staged_span_request.is_some()
            || cmd_config.config.staged_paired_request.is_some()
            || cmd_config.config.staged_base_selectors_request.is_some()
            || unsupported_local_options()
        {
            return Err(cue_error(
                "CUE V1 directory publication requires policy skipping and no other source, registry, resolution, or policy options",
            ));
        }
        let uri = publication_uri(&resolved_registry_uri)?;
        let (cue, warnings) = super::cue_directory_check::snapshot_local_v1(
            Path::new(path),
            super::cue_directory_check::V1DirectoryIntent::PublishWireOnly,
            args.cue_v1_recursive,
            &[
                PACKAGE_PROJECTION,
                ("publication_uri.cue", &uri),
                DIRECTORY_PUBLICATION,
            ],
        )?;
        return publish_cue(&cue, &output, warnings);
    }

    let mut staged_requests = [
        (
            cmd_config.config.staged_metric_request.as_deref(),
            StagedPublicationKind::Metric,
        ),
        (
            cmd_config.config.staged_span_request.as_deref(),
            StagedPublicationKind::Span,
        ),
        (
            cmd_config.config.staged_paired_request.as_deref(),
            StagedPublicationKind::Paired,
        ),
        (
            cmd_config.config.staged_base_selectors_request.as_deref(),
            StagedPublicationKind::BaseSelectors,
        ),
    ]
    .into_iter()
    .filter_map(|(request, kind)| request.map(|path| (path, kind)));
    let staged = staged_requests.next();
    if staged_requests.next().is_some() {
        return Err(cue_error(
            "staged publication requests are mutually exclusive",
        ));
    }
    if let Some((request, kind)) = staged {
        // Only exact named staged publication accepts an explicit standalone policy.
        // Existing config-based skip behavior is preserved. A config-only
        // policy path cannot silently opt a staged request in.
        let policy = args.cue_policy_file.as_deref();
        if cmd_config.config.cue_file.is_some()
            || (cmd_config.config.cue_policy_file.is_some() && policy.is_none())
            || (policy.is_some()
                && !matches!(
                    kind,
                    StagedPublicationKind::Metric
                        | StagedPublicationKind::Span
                        | StagedPublicationKind::Paired
                ))
            || args.registry.registry.is_some()
            || cfg.is_some_and(|c| c.registry.path.is_some())
            || (policy.is_some() == cmd_config.policy.skip_policies)
            || args.policy.policies.is_some()
            || !cmd_config.policy.policies.is_empty()
            || unsupported_local_options()
        {
            return Err(cue_error(
                "staged publication requires --skip-policies, or an explicit --cue-policy-file for a staged metric, span, or pair (not both); other registry, resolution, and policy inputs are unsupported",
            ));
        }
        let (snapshot, warnings) =
            staged_publication_snapshot(request, kind, policy, &resolved_registry_uri)?;
        return publish_cue(&snapshot, &output, warnings);
    }

    if let Some(files) = cmd_config.config.cue_file {
        let cue_policy = cmd_config.config.cue_policy_file.as_deref();
        let finding_modifier = guard_cue_registry_with_finding_filters(
            &files,
            (cue_policy, args.cue_policy_file.is_some()),
            cmd_config.registry.v2,
            &cmd_config.policy,
            &args.registry,
            &args.policy,
            cfg,
        )?;
        return package_cue(
            &files,
            cue_policy,
            finding_modifier,
            &resolved_registry_uri,
            &output,
        );
    }

    if cmd_config.config.cue_policy_file.is_some() {
        return Err(cue_error("--cue-policy-file requires CUE registry files"));
    }

    #[cfg(not(feature = "legacy-rego"))]
    if !cmd_config.policy.skip_policies && cmd_config.policy.policies.is_empty() {
        if let VirtualDirectoryPath::LocalFolder { path } = &cmd_config.registry.registry {
            if unsupported_local_options() {
                return Err(cue_error(
                    "local V2 directory package does not accept these registry, resolution, or policy options",
                ));
            }
            return package_directory(Path::new(path), &resolved_registry_uri, &output);
        }
    }

    info!("Packaging registry `{}`", cmd_config.registry.registry);
    let mut diag_msgs = DiagnosticMessages::empty();
    let weaver = WeaverEngine::new(
        &cmd_config.registry,
        &cmd_config.policy,
        &cmd_config.resolve,
        vdir_loader,
    );
    weaver.preflight_policy()?;
    let registry_path = &cmd_config.registry.registry;

    let mut nfes = vec![];
    let repo = RegistryRepo::try_new_with_loader(None, registry_path, &mut nfes, vdir_loader)?;
    diag_msgs.extend_from_vec(nfes.into_iter().map(DiagnosticMessage::new).collect());

    // we require a definition manifest file to be present for packaging
    let manifest =
        repo.v2_manifest()
            .transpose()?
            .ok_or_else(|| Error::PackagingRequiresManifest {
                registry: registry_path.to_string(),
            })?;

    let definition_manifest = match manifest {
        RegistryManifest::Definition(m) => m,
        RegistryManifest::Publication(m) => {
            return Err(weaver_semconv::Error::UnexpectedPublicationManifest {
                schema_url: m.schema_url.to_string(),
            }
            .into());
        }
    };

    let resolved = weaver.load_and_resolve_repo(repo, &mut diag_msgs)?;

    let resolved_v2 = match resolved {
        crate::weaver::Resolved::V2(v) => v,
        crate::weaver::Resolved::V1(v) => v.try_into()?,
    };
    resolved_v2.check_after_resolution_policy(&mut diag_msgs)?;

    if diag_msgs.has_error() {
        return Err(diag_msgs);
    }

    fs::create_dir_all(&output).map_err(|e| Error::OutputWrite {
        path: output.clone(),
        error: e.to_string(),
    })?;
    let publication_manifest = PublicationRegistryManifest::try_from_registry_manifest(
        &definition_manifest,
        resolved_registry_uri,
    )?;

    write_yaml(&output.join("resolved.yaml"), resolved_v2.resolved_schema())?;
    write_yaml(&output.join("manifest.yaml"), &publication_manifest)?;

    log_success(format!(
        "Registry packaged successfully to `{}`",
        output.display()
    ));

    Ok(ExitDirectives {
        exit_code: 0,
        warnings: (!diag_msgs.is_empty()).then_some(diag_msgs),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use weaver_common::vdir::VirtualDirectoryPath;
    use weaver_semconv::v2::manifest::PUBLICATION_MANIFEST_FILE_FORMAT;

    use crate::registry::{PolicyArgs, RegistryArgs};

    #[test]
    fn test_config_cli_consistency() {
        use crate::registry::tests::assert_config_cli_consistency;
        assert_config_cli_consistency::<RegistryPackageArgs>();
    }

    fn make_args(
        registry_path: &str,
        output: PathBuf,
        v2: bool,
        resolved_registry_uri: &str,
    ) -> RegistryPackageArgs {
        RegistryPackageArgs {
            registry: RegistryArgs {
                registry: Some(VirtualDirectoryPath::LocalFolder {
                    path: registry_path.to_owned(),
                }),
                v2: v2.then_some(true),
                ..Default::default()
            },
            output: Some(output),
            resolved_registry_uri: Some(resolved_registry_uri.to_owned()),
            cue_v1_directory: false,
            cue_v1_recursive: false,
            cue_file: None,
            cue_policy_file: None,
            staged_metric_request: None,
            staged_span_request: None,
            staged_paired_request: None,
            staged_base_selectors_request: None,
            staged_group_reexport_request: None,
            policy: PolicyArgs {
                skip_policies: Some(true),
                ..Default::default()
            },
            diagnostic: Default::default(),
        }
    }

    /// A valid v2 registry with a manifest and a simple definition packages successfully.
    /// Both `resolved.yaml` and `manifest.yaml` are written to the output directory.
    #[test]
    fn test_package_happy_path() {
        let output = tempfile::tempdir().expect("failed to create tempdir");
        let args = make_args(
            "tests/package/valid_registry/",
            output.path().to_path_buf(),
            true,
            "https://test/semconv/1.0.0/resolved.yaml",
        );

        let result = command(&args, None, &VirtualDirectoryLoader::new());
        assert!(result.is_ok(), "Expected success, got: {result:?}");

        // resolved.yaml must exist, be valid YAML, and contain the v2 resolved schema format
        let resolved_path = output.path().join("resolved.yaml");
        assert!(resolved_path.exists(), "resolved.yaml not written");
        let resolved_content =
            fs::read_to_string(&resolved_path).expect("failed to read resolved.yaml");
        let resolved: serde_json::Value =
            serde_saphyr::from_str(&resolved_content).expect("resolved.yaml is not valid YAML");
        assert_eq!(
            resolved["file_format"].as_str(),
            Some("resolved/2.0"),
            "resolved.yaml does not contain the expected v2 resolved schema file_format"
        );

        // manifest.yaml must exist and contain the correct fields
        let manifest_path = output.path().join("manifest.yaml");
        assert!(manifest_path.exists(), "manifest.yaml not written");
        let manifest = match RegistryManifest::try_from_file(&manifest_path, &mut vec![]) {
            Ok(RegistryManifest::Publication(manifest)) => manifest,
            other => panic!("expected manifest.yaml to be a publication manifest, got: {other:?}"),
        };

        assert_eq!(manifest.file_format, PUBLICATION_MANIFEST_FILE_FORMAT);
        assert_eq!(manifest.schema_url.as_str(), "https://test/schemas/1.0.0");
        assert_eq!(
            manifest.resolved_registry_uri,
            "https://test/semconv/1.0.0/resolved.yaml"
        );
        assert_eq!(
            manifest.description.as_deref(),
            Some("A test registry for packaging tests.")
        );
    }

    /// The output directory is created automatically if it does not exist.
    #[test]
    fn test_package_creates_output_dir() {
        let base = tempfile::tempdir().expect("failed to create tempdir");
        let nested_output = base.path().join("deep").join("nested").join("output");
        assert!(!nested_output.exists());

        let args = make_args(
            "tests/package/valid_registry/",
            nested_output.clone(),
            true,
            "https://test/semconv/1.0.0/resolved.yaml",
        );

        let result = command(&args, None, &VirtualDirectoryLoader::new());
        assert!(result.is_ok(), "Expected success, got: {result:?}");
        assert!(nested_output.exists(), "output directory was not created");
        assert!(nested_output.join("resolved.yaml").exists());
        assert!(nested_output.join("manifest.yaml").exists());
    }

    /// Packaging without the `--v2` flag fails immediately with `PackagingRequiresV2`.
    #[test]
    fn test_package_requires_v2_flag() {
        let output = tempfile::tempdir().expect("failed to create tempdir");
        let args = make_args(
            "tests/package/valid_registry/",
            output.path().to_path_buf(),
            false, // v2 = false
            "https://test/semconv/1.0.0/resolved.yaml",
        );

        let result = command(&args, None, &VirtualDirectoryLoader::new());
        assert!(result.is_err());
        let diag_msgs = result.unwrap_err();
        let msg = format!("{diag_msgs:?}");
        assert!(
            msg.contains("PackagingRequiresV2") || msg.contains("--v2"),
            "unexpected error: {msg}"
        );
    }

    /// Packaging a registry that has no manifest fails with `PackagingRequiresManifest`.
    #[test]
    fn test_package_requires_manifest() {
        let output = tempfile::tempdir().expect("failed to create tempdir");
        let args = make_args(
            "tests/package/no_manifest_registry/",
            output.path().to_path_buf(),
            true,
            "https://test/semconv/1.0.0/resolved.yaml",
        );

        let result = command(&args, None, &VirtualDirectoryLoader::new());
        assert!(result.is_err());
        let diag_msgs = result.unwrap_err();
        let msg = format!("{diag_msgs:?}");
        assert!(
            msg.contains("PackagingRequiresManifest") || msg.contains("manifest"),
            "unexpected error: {msg}"
        );
    }

    /// A definition file that references a nonexistent attribute fails during resolution.
    #[test]
    fn test_package_invalid_definition() {
        let output = tempfile::tempdir().expect("failed to create tempdir");
        let args = make_args(
            "tests/package/invalid_definition_registry/",
            output.path().to_path_buf(),
            true,
            "https://test/semconv/1.0.0/resolved.yaml",
        );

        let result = command(&args, None, &VirtualDirectoryLoader::new());
        assert!(
            result.is_err(),
            "Expected resolution failure for invalid definition"
        );
        // No output files should have been written
        assert!(!output.path().join("resolved.yaml").exists());
        assert!(!output.path().join("manifest.yaml").exists());
    }

    #[cfg(not(feature = "legacy-rego"))]
    #[test]
    fn legacy_package_without_rego_does_not_create_or_clobber_output() {
        let sandbox = tempfile::tempdir().expect("tempdir");
        let output = sandbox.path().join("out");
        let mut args = make_args(
            "tests/package/valid_registry/",
            output.clone(),
            true,
            "https://test/semconv/1.0.0/resolved.yaml",
        );
        args.policy.skip_policies = None;
        args.policy.policies = Some(vec![VirtualDirectoryPath::LocalFolder {
            path: "explicit-policy.rego".to_owned(),
        }]);
        let loader = VirtualDirectoryLoader::new();
        let assert_refused = || {
            let result = command(&args, None, &loader);
            let diag = result.err().expect("default Rego is required");
            let expected: DiagnosticMessages =
                crate::weaver::Error::from(weaver_checker::Error::RegoUnavailable).into();
            // Compare the serialized diagnostic type, not incidental ANSI rendering.
            assert_eq!(
                serde_json::to_value(diag).unwrap()[0]["error"],
                serde_json::to_value(expected).unwrap()[0]["error"]
            );
        };
        assert_refused();
        assert!(!output.exists());

        fs::create_dir(&output).expect("create previous output directory");
        for filename in ["resolved.yaml", "manifest.yaml"] {
            fs::write(output.join(filename), b"previous output").expect("write previous output");
        }
        assert_refused();
        for filename in ["resolved.yaml", "manifest.yaml"] {
            assert_eq!(
                fs::read(output.join(filename)).expect("read previous output"),
                b"previous output"
            );
        }
    }
}

#[cfg(test)]
mod diagnostic_pilot;
