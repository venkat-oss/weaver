// SPDX-License-Identifier: Apache-2.0

//! Package a semantic convention registry.

use std::fs;
use std::io::BufWriter;
use std::path::{Path, PathBuf};
use std::process::Command;

use clap::Args;
use log::info;
use weaver_checker::PolicyFinding;
use weaver_common::log_success;

use weaver_common::diagnostic::{DiagnosticMessage, DiagnosticMessages};
use weaver_semconv::registry_repo::RegistryRepo;
use weaver_semconv::v2::manifest::{PublicationRegistryManifest, RegistryManifest};

use crate::registry::{load_config, Error, PolicyArgs, RegistryArgs};
use crate::weaver::WeaverEngine;
use crate::{DiagnosticArgs, ExitDirectives};
use weaver_common::vdir::VirtualDirectoryLoader;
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

    /// CUE registry source file (repeat for multiple files). Requires CUE on PATH
    /// and either a CUE policy file or effective policy skipping.
    #[arg(long, conflicts_with = "registry")]
    #[config]
    cue_file: Option<Vec<PathBuf>>,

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

fn cue_error(error: impl std::fmt::Display) -> DiagnosticMessages {
    Error::Config {
        error: format!("CUE registry packaging: {error}"),
    }
    .into()
}

#[expect(
    clippy::create_dir,
    reason = "reserve a fresh output without overwriting"
)]
fn package_cue(
    files: &[PathBuf],
    policy: Option<&Path>,
    resolved_registry_uri: &str,
    output: &Path,
) -> Result<ExitDirectives, DiagnosticMessages> {
    let staging = tempfile::tempdir().map_err(cue_error)?;
    let registry = staging.path().join("registry.cue");
    let package = staging.path().join("package.cue");
    let uri = staging.path().join("publication_uri.cue");
    fs::write(&registry, include_str!("../../cue-native/registry.cue")).map_err(cue_error)?;
    fs::write(&package, include_str!("../../cue-native/package.cue")).map_err(cue_error)?;
    let encoded_uri = serde_json::to_string(resolved_registry_uri).map_err(cue_error)?;
    fs::write(
        &uri,
        format!("package registry\n_resolvedRegistryURI: {encoded_uri}\n"),
    )
    .map_err(cue_error)?;

    let mut contract = vec![registry, package, uri];
    if policy.is_some() {
        for (name, source) in [
            (
                "materialized.cue",
                include_str!("../../cue-native/materialized.cue"),
            ),
            (
                "package_policy.cue",
                include_str!("../../cue-native/package-policy.cue"),
            ),
        ] {
            let path = staging.path().join(name);
            fs::write(&path, source).map_err(cue_error)?;
            contract.push(path);
        }
    }

    // All CUE invocations read the same snapshot of the standalone inputs.
    let inputs = files
        .iter()
        .map(PathBuf::as_path)
        .chain(policy)
        .enumerate()
        .map(|(index, path)| {
            if path.extension().is_none_or(|ext| ext != "cue") {
                return Err(cue_error(format!(
                    "expected a CUE file: {}",
                    path.display()
                )));
            }
            let meta = fs::metadata(path)
                .map_err(|e| cue_error(format!("could not read {}: {e}", path.display())))?;
            if !meta.is_file() {
                return Err(cue_error(format!(
                    "expected a regular CUE file: {}",
                    path.display()
                )));
            }
            let input = staging.path().join(format!("input_{index}.cue"));
            let _ = fs::copy(path, &input)
                .map_err(|e| cue_error(format!("could not read {}: {e}", path.display())))?;
            Ok(input)
        })
        .collect::<Result<Vec<_>, DiagnosticMessages>>()?;
    let run_cue = |args: &[&str]| -> Result<Vec<u8>, DiagnosticMessages> {
        let result = Command::new("cue")
            .args(args)
            .args(&contract)
            .args(&inputs)
            .output()
            .map_err(|e| cue_error(format!("could not run cue on PATH: {e}")))?;
        if !result.status.success() {
            return Err(cue_error(format!(
                "cue {} failed ({}): {}",
                args[0],
                result.status,
                String::from_utf8_lossy(&result.stderr).trim()
            )));
        }
        Ok(result.stdout)
    };
    let _ = run_cue(&["vet", "-c"])?;
    if let Some(policy) = policy {
        let report = run_cue(&["export", "-e", "packageFindings", "--out", "json"])?;
        let findings: Vec<PolicyFinding> = serde_json::from_slice(&report).map_err(cue_error)?;
        if !findings.is_empty() {
            return Err(DiagnosticMessages::new(
                findings
                    .into_iter()
                    .map(|finding| {
                        DiagnosticMessage::new(weaver_checker::Error::PolicyViolation {
                            provenance: policy.display().to_string(),
                            violation: Box::new(finding),
                        })
                    })
                    .collect(),
            ));
        }
    }
    let rendered = run_cue(&["export", "-e", "publicationWire", "--out", "json"])?;
    let rendered: CuePackage = serde_json::from_slice(&rendered).map_err(cue_error)?;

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
        warnings: None,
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

    if let Some(files) = cmd_config.config.cue_file {
        if files.is_empty() {
            return Err(cue_error("at least one CUE file is required"));
        }
        if args.registry.registry.is_some() || cfg.is_some_and(|c| c.registry.path.is_some()) {
            return Err(cue_error(
                "CUE files and a registry path are mutually exclusive",
            ));
        }
        let cue_policy = cmd_config.config.cue_policy_file.as_deref();
        if cue_policy.is_some() {
            if cmd_config.policy.skip_policies {
                return Err(cue_error(
                    "cannot combine a CUE policy with policy skipping",
                ));
            }
            if args.policy.policies.is_some()
                || args.policy.policy_timeout.is_some()
                || cmd_config.policy.display_policy_coverage
                || cfg.is_some_and(|c| {
                    c.policy.paths.is_some()
                        || c.policy.timeout.is_some()
                        || c.policy.finding_filters.is_some()
                })
            {
                return Err(cue_error(
                    "CUE package policies do not support Weaver's Rego policy paths, timeout, coverage, or finding filters",
                ));
            }
        } else if !cmd_config.policy.skip_policies {
            return Err(cue_error(
                "the CUE backend cannot enforce Weaver policies; select --cue-policy-file, use a YAML registry, or explicitly disable policies with --skip-policies=true",
            ));
        }
        return package_cue(&files, cue_policy, &resolved_registry_uri, &output);
    }

    if cmd_config.config.cue_policy_file.is_some() {
        return Err(cue_error("--cue-policy-file requires CUE registry files"));
    }

    info!("Packaging registry `{}`", cmd_config.registry.registry);
    let mut diag_msgs = DiagnosticMessages::empty();
    let weaver = WeaverEngine::new(
        &cmd_config.registry,
        &cmd_config.policy,
        &cmd_config.resolve,
        vdir_loader,
    );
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
            cue_file: None,
            cue_policy_file: None,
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
}
