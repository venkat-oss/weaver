// SPDX-License-Identifier: Apache-2.0

//! An explicit installed role, not an authorization credential.

use std::ffi::OsStr;
use std::path::PathBuf;

const EXE: &str = "weaver-paired-local-v2-stats";
const PROBE: &str = "--internal-probe-paired-local-v2-stats";

pub(crate) fn installed_executable() -> Option<PathBuf> {
    let path = std::env::current_exe().ok()?;
    let is_role = path.file_name() == Some(OsStr::new(EXE))
        && path.parent().and_then(|directory| directory.file_name()) == Some(OsStr::new("libexec"));
    is_role.then_some(path)
}

pub(crate) fn capability_probe() -> bool {
    let mut args = std::env::args_os().skip(1);
    if args.next().as_deref() != Some(OsStr::new(PROBE))
        || args.next().is_some()
        || installed_executable().is_none()
    {
        return false;
    }
    crate::paired_cue_identity::print_probe(EXE);
    true
}
