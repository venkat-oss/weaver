// SPDX-License-Identifier: Apache-2.0

//! Bounded, explicit recursive collection for the local V1 source adapter.

use std::fs;
use std::path::{Component, Path, PathBuf};

use weaver_common::diagnostic::DiagnosticMessages;

use super::{cue_error, LocalDirectory, MAX_DEFINITIONS, SOURCE_POLICY};

const MAX_DIRECTORY_DEPTH: usize = 3;
const MAX_SUBDIRECTORIES: usize = 16;
const MAX_ENTRIES: usize = 64;

/// Collect every accepted entry under a stable local root.
pub(super) fn scan(path: &Path) -> Result<LocalDirectory, DiagnosticMessages> {
    check_root_chain(path)?;
    let mut tree = Tree {
        inventory: LocalDirectory {
            models: Vec::new(),
            manifest: None,
            policy: None,
        },
        directories: 0,
        entries: 0,
    };
    tree.visit(path, "", 0)?;
    tree.inventory.models.sort_by(|a, b| a.0.cmp(&b.0));
    Ok(tree.inventory)
}

fn check_root_chain(path: &Path) -> Result<(), DiagnosticMessages> {
    let mut prefix = PathBuf::new();
    for part in path.components() {
        match part {
            Component::Prefix(_) | Component::RootDir | Component::CurDir => {
                prefix.push(part.as_os_str());
            }
            Component::ParentDir => {
                return Err(cue_error(
                    "recursive V1 directory requires a root without parent traversal",
                ));
            }
            Component::Normal(part) => {
                prefix.push(part);
                check_directory(&prefix)?;
            }
        }
    }
    check_directory(path)
}

fn check_directory(path: &Path) -> Result<(), DiagnosticMessages> {
    let item = fs::symlink_metadata(path)
        .map_err(|err| cue_error(format!("{}: {err}", path.display())))?;
    if !item.is_dir() || item.file_type().is_symlink() {
        return Err(cue_error(format!(
            "recursive V1 directory requires real directories without symlinks: {}",
            path.display()
        )));
    }
    Ok(())
}

struct Tree {
    inventory: LocalDirectory,
    directories: usize,
    entries: usize,
}

impl Tree {
    fn visit(
        &mut self,
        directory: &Path,
        relative: &str,
        depth: usize,
    ) -> Result<(), DiagnosticMessages> {
        check_directory(directory)?;
        let mut entries = Vec::new();
        for entry in fs::read_dir(directory)
            .map_err(|err| cue_error(format!("{}: {err}", directory.display())))?
        {
            self.entries += 1;
            if self.entries > MAX_ENTRIES {
                return Err(cue_error(format!(
                    "recursive V1 directory accepts at most {MAX_ENTRIES} entries"
                )));
            }
            entries.push(entry.map_err(cue_error)?);
        }
        entries.sort_by_key(fs::DirEntry::file_name);

        for entry in entries {
            let physical = entry.path();
            let filename = entry.file_name();
            let name = filename
                .to_str()
                .filter(|name| !name.contains('\\') && !name.chars().any(char::is_control))
                .ok_or_else(|| {
                    cue_error(format!(
                        "recursive V1 directory requires portable UTF-8 path components: {}",
                        physical.display()
                    ))
                })?;
            let logical = if relative.is_empty() {
                name.to_owned()
            } else {
                format!("{relative}/{name}")
            };
            let kind = entry.file_type().map_err(cue_error)?;
            let manifest = matches!(name, "manifest.yaml" | "manifest.yml");
            if name == SOURCE_POLICY || name.ends_with(".rego") {
                return Err(cue_error(format!(
                    "recursive V1 directory does not accept policy files: {}",
                    physical.display()
                )));
            }
            if manifest {
                if depth != 0 || !kind.is_file() {
                    return Err(cue_error(format!(
                        "recursive V1 directory requires one regular root manifest: {}",
                        physical.display()
                    )));
                }
                if self.inventory.manifest.replace(physical).is_some() {
                    return Err(cue_error(
                        "recursive V1 directory accepts at most one root manifest",
                    ));
                }
                continue;
            }
            let definition = name.ends_with(".yaml") || name.ends_with(".yml");
            if name == "registry_manifest.yaml" || name == "schema-next.yaml" {
                return Err(cue_error(format!(
                    "recursive V1 directory does not accept legacy manifests or schema artifacts: {}",
                    physical.display()
                )));
            }
            if kind.is_dir() && !definition {
                self.directories += 1;
                if depth >= MAX_DIRECTORY_DEPTH || self.directories > MAX_SUBDIRECTORIES {
                    return Err(cue_error(format!(
                        "recursive V1 directory limits are {MAX_DIRECTORY_DEPTH} levels and {MAX_SUBDIRECTORIES} subdirectories"
                    )));
                }
                self.visit(&physical, &logical, depth + 1)?;
            } else if kind.is_file() && definition {
                if self.inventory.models.len() >= MAX_DEFINITIONS {
                    return Err(cue_error(format!(
                        "recursive V1 directory accepts at most {MAX_DEFINITIONS} authored definitions"
                    )));
                }
                self.inventory.models.push((logical, physical));
            } else {
                return Err(cue_error(format!(
                    "unsupported recursive V1 directory entry (symlinks and special files are not followed): {}",
                    physical.display()
                )));
            }
        }
        Ok(())
    }
}
