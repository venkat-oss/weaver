// SPDX-License-Identifier: Apache-2.0

//! Validate and atomically publish a bounded flat CUE file plan.

use std::collections::BTreeSet;
use std::path::{Path, PathBuf};
use weaver_common::diagnostic::DiagnosticMessages;

use super::{cue_error, CueRegistry, LocalGeneratedFile};

#[cfg(target_os = "linux")]
mod source {
    use super::{cue_error, CueRegistry, DiagnosticMessages, Path, PathBuf};
    use rustix::fs::{fstat, open, openat, FileType, Mode, OFlags};
    use std::{fs, io::Read, os::fd::AsRawFd};

    const MAX_SOURCE: u64 = 262_144;
    // A path-only descriptor does not open a FIFO/device for reading. Once
    // its inode is proved to be regular, procfs reopens that exact inode.
    const OPEN_FILE: OFlags = OFlags::PATH.union(OFlags::NOFOLLOW).union(OFlags::CLOEXEC);

    fn read_regular(fd: rustix::fd::OwnedFd, path: &Path) -> Result<String, DiagnosticMessages> {
        let stat = fstat(&fd)
            .map_err(|error| cue_error(format!("could not inspect {}: {error}", path.display())))?;
        if FileType::from_raw_mode(stat.st_mode) != FileType::RegularFile {
            return Err(cue_error(format!(
                "expected a regular CUE file: {}",
                path.display()
            )));
        }
        let mut bytes = Vec::new();
        let anchored_file = format!("/proc/self/fd/{}", fd.as_raw_fd());
        let _ = fs::File::open(anchored_file)
            .map_err(|error| cue_error(format!("could not open {}: {error}", path.display())))?
            .take(MAX_SOURCE + 1)
            .read_to_end(&mut bytes)
            .map_err(cue_error)?;
        if u64::try_from(bytes.len()).map_err(cue_error)? > MAX_SOURCE {
            return Err(cue_error(format!(
                "CUE source exceeds 256 KiB: {}",
                path.display()
            )));
        }
        String::from_utf8(bytes).map_err(cue_error)
    }

    pub(super) fn generator(folder: &Path) -> Result<String, DiagnosticMessages> {
        let parent = open(
            folder,
            OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::DIRECTORY | OFlags::CLOEXEC,
            Mode::empty(),
        )
        .map_err(|error| {
            cue_error(format!(
                "expected a real generator directory {}: {error}",
                folder.display()
            ))
        })?;
        let path = folder.join("generator.cue");
        let fd = openat(&parent, "generator.cue", OPEN_FILE, Mode::empty()).map_err(|error| {
            cue_error(format!(
                "expected a regular CUE file {}: {error}",
                path.display()
            ))
        })?;
        read_regular(fd, &path)
    }

    fn copy_model(path: &Path, staged: &Path) -> Result<(), DiagnosticMessages> {
        if path.extension().is_none_or(|ext| ext != "cue") {
            return Err(cue_error(format!(
                "expected a CUE file: {}",
                path.display()
            )));
        }
        let fd = open(path, OPEN_FILE, Mode::empty()).map_err(|error| {
            cue_error(format!(
                "expected a regular CUE file {}: {error}",
                path.display()
            ))
        })?;
        fs::write(staged, read_regular(fd, path)?).map_err(cue_error)
    }

    pub(super) fn registry(
        files: &[PathBuf],
        policy: Option<&Path>,
        projections: &[(&str, &str)],
    ) -> Result<CueRegistry, DiagnosticMessages> {
        if files.len() > 32 {
            return Err(cue_error(
                "flat generator supports at most 32 CUE registry files",
            ));
        }
        let stage = tempfile::tempdir().map_err(cue_error)?;
        let files = files
            .iter()
            .enumerate()
            .map(|(i, path)| {
                let staged = stage.path().join(format!("model_{i}.cue"));
                copy_model(path, &staged)?;
                Ok(staged)
            })
            .collect::<Result<Vec<_>, DiagnosticMessages>>()?;
        let staged_policy = stage.path().join("policy.cue");
        if let Some(path) = policy {
            copy_model(path, &staged_policy)?;
        }
        let mut result = CueRegistry::snapshot_offline(
            &files,
            policy.map(|_| staged_policy.as_path()),
            projections,
        )?;
        if let Some(path) = policy {
            result.set_policy_provenance(path.to_path_buf());
        }
        Ok(result)
    }
}

pub(super) fn read_generator(path: &Path) -> Result<String, DiagnosticMessages> {
    #[cfg(target_os = "linux")]
    {
        source::generator(path)
    }
    #[cfg(not(target_os = "linux"))]
    {
        let _ = path;
        Err(cue_error(UNSUPPORTED_HOST))
    }
}

pub(super) fn snapshot_registry(
    files: &[PathBuf],
    policy: Option<&Path>,
    projections: &[(&str, &str)],
) -> Result<CueRegistry, DiagnosticMessages> {
    #[cfg(target_os = "linux")]
    {
        source::registry(files, policy, projections)
    }
    #[cfg(not(target_os = "linux"))]
    {
        let _ = (files, policy, projections);
        Err(cue_error(UNSUPPORTED_HOST))
    }
}

const UNSUPPORTED_HOST: &str =
    "flat CUE file generation requires Linux atomic no-replace publication";

pub(super) fn require_supported_if(enabled: bool) -> Result<(), DiagnosticMessages> {
    if enabled && !cfg!(target_os = "linux") {
        return Err(cue_error(UNSUPPORTED_HOST));
    }
    Ok(())
}

#[derive(Clone, Copy)]
pub(super) enum RustAttributeNamespace {
    Client,
    Server,
    Error,
}

impl RustAttributeNamespace {
    pub(super) fn selection(self) -> &'static str {
        match self {
            Self::Client => "package registry\nrustAttributeNamespace: \"client\"\n",
            Self::Server => "package registry\nrustAttributeNamespace: \"server\"\n",
            Self::Error => "package registry\nrustAttributeNamespace: \"error\"\n",
        }
    }

    pub(super) fn projection(self) -> &'static str {
        match self {
            Self::Client | Self::Server => {
                include_str!("../../../cue-native/rust-attribute-namespace.cue")
            }
            Self::Error => include_str!("../../../cue-native/rust-attribute-error-namespace.cue"),
        }
    }

    fn path(self) -> &'static str {
        match self {
            Self::Client => "attributes/client.rs",
            Self::Server => "attributes/server.rs",
            Self::Error => "attributes/error.rs",
        }
    }
}

#[derive(Clone, Copy)]
pub(super) enum OutputLayout<'a> {
    Flat,
    RustAttributeIndex,
    RustMetricIndex,
    RustAttributeNamespace(RustAttributeNamespace),
    AttributeTree {
        namespaces: &'a [String],
        selected: Option<&'a str>,
    },
    MetricTree {
        namespaces: &'a [String],
    },
}

impl OutputLayout<'_> {
    fn version(self) -> &'static str {
        match self {
            Self::Flat => "weaver.generator.files/v1",
            Self::RustAttributeIndex => "weaver.generator.rust-attribute-index/v1",
            Self::RustMetricIndex => "weaver.generator.rust-metric-index/v1",
            Self::RustAttributeNamespace(_) => "weaver.generator.rust-attribute-namespace/v1",
            Self::AttributeTree { .. } => "weaver.generator.attribute-tree/v1",
            Self::MetricTree { .. } => "weaver.generator.metric-tree/v1",
        }
    }

    fn directory(self) -> Option<&'static str> {
        match self {
            Self::Flat => None,
            Self::RustAttributeIndex
            | Self::RustAttributeNamespace(_)
            | Self::AttributeTree { .. } => Some("attributes"),
            Self::RustMetricIndex | Self::MetricTree { .. } => Some("metrics"),
        }
    }
}

pub(super) fn publish(
    output: &Path,
    version: Option<&str>,
    files: &[LocalGeneratedFile],
    layout: OutputLayout<'_>,
) -> Result<(), DiagnosticMessages> {
    require_supported_if(true)?;
    validate(version, files, layout)?;
    install(output, files, layout)
}

fn validate(
    version: Option<&str>,
    files: &[LocalGeneratedFile],
    layout: OutputLayout<'_>,
) -> Result<(), DiagnosticMessages> {
    if version != Some(layout.version()) || !(1..=16).contains(&files.len()) {
        return Err(cue_error("expected one bounded v1 generated file plan"));
    }
    let fixed_rust_path = match layout {
        OutputLayout::RustAttributeIndex => Some("attributes/mod.rs"),
        OutputLayout::RustMetricIndex => Some("metrics/mod.rs"),
        OutputLayout::RustAttributeNamespace(namespace) => Some(namespace.path()),
        _ => None,
    };
    if let Some(expected) = fixed_rust_path {
        return match files {
            [file] if file.path == expected && (1..=65_536).contains(&file.contents.len()) => {
                Ok(())
            }
            _ => Err(cue_error(format!(
                "expected exactly one bounded {expected} artifact"
            ))),
        };
    }
    let mut paths = BTreeSet::new();
    let mut bytes = 0;
    for file in files {
        let filename = if let Some(directory) = layout.directory() {
            file.path
                .strip_prefix(directory)
                .and_then(|relative| relative.strip_prefix('/'))
                .ok_or_else(|| {
                    cue_error(format!(
                        "expected generated path under literal {directory}/"
                    ))
                })?
        } else {
            file.path.as_str()
        };
        let (stem, extension) = filename.split_once('.').unwrap_or_default();
        let reserved = matches!(stem, "con" | "prn" | "aux" | "nul")
            || ((stem.starts_with("com") || stem.starts_with("lpt"))
                && stem.len() == 4
                && matches!(stem.as_bytes()[3], b'1'..=b'9'));
        if !matches!(extension, "txt" | "md")
            || !(1..=32).contains(&stem.len())
            || !stem.as_bytes().first().is_some_and(u8::is_ascii_lowercase)
            || !stem
                .bytes()
                .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || matches!(c, b'-' | b'_'))
            || reserved
        {
            return Err(cue_error("invalid generated flat filename"));
        }
        let authorization = match layout {
            OutputLayout::Flat
            | OutputLayout::RustAttributeIndex
            | OutputLayout::RustMetricIndex
            | OutputLayout::RustAttributeNamespace(_) => None,
            OutputLayout::AttributeTree {
                namespaces,
                selected,
            } => Some((namespaces, selected, "attribute")),
            OutputLayout::MetricTree { namespaces } => Some((namespaces, None, "metric")),
        };
        if let Some((namespaces, selected, kind)) = authorization {
            if extension != "md"
                || !namespaces.iter().any(|namespace| namespace == stem)
                || selected.is_some_and(|namespace| namespace != stem)
            {
                return Err(cue_error(format!(
                    "generated filename does not match a selected {kind} namespace",
                )));
            }
        }
        if !paths.insert(&file.path) {
            return Err(cue_error("duplicate output filename"));
        }
        if file.contents.len() > 65_536 {
            return Err(cue_error("generated file exceeds 64 KiB"));
        }
        bytes += file.contents.len();
    }
    if bytes > 262_144 {
        return Err(cue_error("generated file plan exceeds 256 KiB"));
    }
    Ok(())
}

// Reject lexical aliases before Path normalization hides them.
#[cfg(target_os = "linux")]
fn enforce_output_spelling(output: &Path) -> Result<(), DiagnosticMessages> {
    use std::os::unix::ffi::OsStrExt;
    let bytes = output.as_os_str().as_bytes();
    let relative = bytes.strip_prefix(b"/").unwrap_or(bytes);
    if relative
        .split(|byte| *byte == b'/')
        .any(|part| part.is_empty() || part == b"." || part == b"..")
    {
        return Err(cue_error(
            "expected an unambiguous output path without dot components or empty separators",
        ));
    }
    Ok(())
}

#[cfg(target_os = "linux")]
fn install(
    output: &Path,
    files: &[LocalGeneratedFile],
    layout: OutputLayout<'_>,
) -> Result<(), DiagnosticMessages> {
    use super::Error;
    use rustix::fs::{fstat, open, renameat_with, Mode, OFlags, RenameFlags};
    use std::{
        fs,
        io::Write,
        os::{
            fd::AsRawFd,
            unix::fs::{DirBuilderExt, PermissionsExt},
        },
    };
    use weaver_common::log_success;

    let write_error = |error: std::io::Error| Error::OutputWrite {
        path: output.to_path_buf(),
        error: error.to_string(),
    };
    enforce_output_spelling(output)?;
    let name = output
        .file_name()
        .ok_or_else(|| cue_error("expected a new output directory basename"))?;
    let parent = output
        .parent()
        .filter(|path| !path.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    let parent_fd = open(
        parent,
        OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
        Mode::empty(),
    )
    .map_err(|error| write_error(error.into()))?;
    let parent_stat = fstat(&parent_fd).map_err(|error| write_error(error.into()))?;
    if parent_stat.st_uid != rustix::process::geteuid().as_raw() || parent_stat.st_mode & 0o022 != 0
    {
        return Err(cue_error(
            "flat generator output parent must be caller-owned and not writable by group or others",
        ));
    }
    // Anchor staging and publication to the same open parent. A missing
    // procfs or atomic no-replace capability has no replace-capable fallback.
    let anchor = PathBuf::from(format!("/proc/self/fd/{}", parent_fd.as_raw_fd()));
    let stage = tempfile::Builder::new()
        .prefix(".weaver-flat-")
        .tempdir_in(anchor)
        .map_err(write_error)?;
    fs::set_permissions(stage.path(), fs::Permissions::from_mode(0o700)).map_err(write_error)?;
    if let Some(name) = layout.directory() {
        let child = stage.path().join(name);
        fs::DirBuilder::new()
            .mode(0o700)
            .create(&child)
            .map_err(write_error)?;
        fs::set_permissions(&child, fs::Permissions::from_mode(0o700)).map_err(write_error)?;
    }
    for file in files {
        fs::File::create_new(stage.path().join(&file.path))
            .and_then(|mut handle| handle.write_all(file.contents.as_bytes()))
            .map_err(write_error)?;
    }
    let staged_name = stage
        .path()
        .file_name()
        .ok_or_else(|| cue_error("missing generated staging basename"))?;
    if let Err(error) = renameat_with(
        &parent_fd,
        staged_name,
        &parent_fd,
        name,
        RenameFlags::NOREPLACE,
    ) {
        if error == rustix::io::Errno::EXIST {
            return Err(cue_error("flat generator output already exists"));
        }
        return Err(write_error(error.into()).into());
    }
    let _ = stage.keep();
    log_success(format!("Generated {}", output.display()));
    Ok(())
}

#[cfg(not(target_os = "linux"))]
fn install(
    _output: &Path,
    _files: &[LocalGeneratedFile],
    _layout: OutputLayout<'_>,
) -> Result<(), DiagnosticMessages> {
    require_supported_if(true)
}

#[cfg(test)]
mod tests {
    use super::{validate, LocalGeneratedFile, OutputLayout, RustAttributeNamespace};

    fn validate_flat(
        version: Option<&str>,
        files: &[LocalGeneratedFile],
    ) -> Result<(), weaver_common::diagnostic::DiagnosticMessages> {
        validate(version, files, OutputLayout::Flat)
    }

    fn file(path: &str, size: usize) -> LocalGeneratedFile {
        LocalGeneratedFile {
            path: path.to_owned(),
            contents: "a".repeat(size),
        }
    }

    #[test]
    fn attribute_tree_checks_prefix_version_and_canonical_selection() {
        let namespaces = vec!["my".to_owned(), "attr2".to_owned()];
        let layout = OutputLayout::AttributeTree {
            namespaces: &namespaces,
            selected: Some("my"),
        };
        let version = Some("weaver.generator.attribute-tree/v1");
        assert!(validate(version, &[file("attributes/my.md", 0)], layout).is_ok());
        for path in [
            "my.md",
            "attributes/attr2.md",
            "attributes/unknown.md",
            "attributes/my.txt",
            "attributes/nested/my.md",
            "attributes/../my.md",
        ] {
            assert!(
                validate(version, &[file(path, 0)], layout).is_err(),
                "{path}"
            );
        }
        assert!(validate(
            Some("weaver.generator.files/v1"),
            &[file("attributes/my.md", 0)],
            layout,
        )
        .is_err());
        assert!(validate_flat(
            Some("weaver.generator.files/v1"),
            &[file("attributes/my.md", 0)],
        )
        .is_err());
    }

    #[test]
    fn metric_tree_host_requires_authorized_namespaces_and_its_version() {
        let namespaces = vec!["app".to_owned(), "rpc".to_owned()];
        let layout = OutputLayout::MetricTree {
            namespaces: &namespaces,
        };
        let version = Some("weaver.generator.metric-tree/v1");
        let files = [file("metrics/app.md", 0), file("metrics/rpc.md", 0)];
        assert!(validate(version, &files, layout).is_ok());
        assert!(validate(Some("weaver.generator.attribute-tree/v1"), &files, layout).is_err());
        for path in [
            "metrics/fabricated.md",
            "attributes/app.md",
            "metrics/app.txt",
            "metrics/nested/app.md",
            "metrics/../app.md",
        ] {
            assert!(
                validate(version, &[file("metrics/app.md", 0), file(path, 0)], layout).is_err()
            );
        }
    }

    #[test]
    fn rust_index_layout_grants_exactly_one_bounded_file() {
        let layout = OutputLayout::RustAttributeIndex;
        let version = Some("weaver.generator.rust-attribute-index/v1");
        assert!(validate(version, &[file("attributes/mod.rs", 1)], layout).is_ok());
        assert!(validate(version, &[file("attributes/mod.rs", 0)], layout).is_err());
        assert!(validate(version, &[file("attributes/mod.rs", 65_537)], layout).is_err());
        for wrong in [
            "mod.rs",
            "attributes/../mod.rs",
            "attributes/extra.rs",
            "attributes/mod.md",
        ] {
            assert!(validate(version, &[file(wrong, 1)], layout).is_err());
        }
        assert!(validate(
            version,
            &[file("attributes/mod.rs", 1), file("attributes/other.rs", 1)],
            layout
        )
        .is_err());
        assert!(validate_flat(version, &[file("attributes/mod.rs", 1)]).is_err());
    }

    #[test]
    fn rust_metric_index_layout_grants_only_its_fixed_bounded_path() {
        let layout = OutputLayout::RustMetricIndex;
        let version = Some("weaver.generator.rust-metric-index/v1");
        assert!(validate(version, &[file("metrics/mod.rs", 1)], layout).is_ok());
        assert!(validate(version, &[file("metrics/mod.rs", 0)], layout).is_err());
        assert!(validate(version, &[file("metrics/mod.rs", 65_537)], layout).is_err());
        for wrong in [
            "attributes/mod.rs",
            "metrics/../mod.rs",
            "metrics/extra.rs",
            "metrics/mod.md",
        ] {
            assert!(validate(version, &[file(wrong, 1)], layout).is_err());
        }
        assert!(validate(
            version,
            &[file("metrics/mod.rs", 1), file("metrics/mod.rs", 1)],
            layout
        )
        .is_err());
        assert!(validate(
            Some("weaver.generator.rust-attribute-index/v1"),
            &[file("metrics/mod.rs", 1)],
            layout
        )
        .is_err());
    }

    #[test]
    fn rust_namespace_layout_requires_the_independently_selected_fixed_path() {
        let version = Some("weaver.generator.rust-attribute-namespace/v1");
        let client = OutputLayout::RustAttributeNamespace(RustAttributeNamespace::Client);
        let server = OutputLayout::RustAttributeNamespace(RustAttributeNamespace::Server);
        assert!(validate(version, &[file("attributes/client.rs", 5)], client).is_ok());
        assert!(validate(version, &[file("attributes/server.rs", 5)], server).is_ok());
        for path in [
            "attributes/server.rs",
            "attributes/client.rs/leaf",
            "attributes/../client.rs",
            "attributes//client.rs",
            "attributes/mod.rs",
        ] {
            assert!(
                validate(version, &[file(path, 5)], client).is_err(),
                "{path}"
            );
        }
        assert!(validate(
            Some("weaver.generator.rust-attribute-index/v1"),
            &[file("attributes/client.rs", 5)],
            client
        )
        .is_err());
        assert!(validate(
            version,
            &[
                file("attributes/client.rs", 5),
                file("attributes/server.rs", 5)
            ],
            client
        )
        .is_err());
    }

    #[test]
    fn rust_error_enum_layout_keeps_its_own_fixed_path() {
        let version = Some("weaver.generator.rust-attribute-namespace/v1");
        let layout = OutputLayout::RustAttributeNamespace(RustAttributeNamespace::Error);
        assert!(validate(version, &[file("attributes/error.rs", 5)], layout).is_ok());
        for path in [
            "attributes/client.rs",
            "attributes/server.rs",
            "attributes/mod.rs",
            "attributes/../error.rs",
        ] {
            assert!(validate(version, &[file(path, 5)], layout).is_err());
        }
    }

    #[test]
    fn host_flat_plan_validation_defends_against_unqualified_emitter() {
        let version = Some("weaver.generator.files/v1");
        assert!(validate_flat(version, &[file("index.txt", 65_536), file("notes.md", 0)]).is_ok());
        assert!(validate_flat(version, &[file("index.txt", 65_537)]).is_err());
        assert!(validate_flat(version, &[file("index.txt", 0), file("index.txt", 0)]).is_err());
        for path in [
            "../escape.txt",
            "c:/escape.txt",
            "nested/escape.txt",
            "lpt1.txt",
            "mode.CON.txt",
        ] {
            assert!(validate_flat(version, &[file(path, 0)]).is_err(), "{path}");
        }
        assert!(validate_flat(
            version,
            &[
                file("a.txt", 65_536),
                file("b.txt", 65_536),
                file("c.txt", 65_536),
                file("d.txt", 65_536),
                file("e.txt", 1)
            ]
        )
        .is_err());
    }
}
