// SPDX-License-Identifier: Apache-2.0

//! Restricted launcher role. It never enters ordinary Weaver dispatch.

use std::ffi::{OsStr, OsString};
use std::path::{Path, PathBuf};

pub(crate) const ENABLED: bool = true;
const EXE: &str = "weaver-native-local-v2-stats";
const PROBE: &str = "--internal-probe-native-local-v2-stats";
pub(crate) const CONTRACT: &str = "weaver-native-local-v2-stats/v1";

pub(crate) enum Request {
    Probe,
    Stats(PathBuf),
}

pub(crate) fn request(
    installed: &Path,
    mut args: impl Iterator<Item = OsString>,
) -> Result<Request, &'static str> {
    // Role is not a signature or a privilege boundary. It routes the dedicated
    // artifact but cannot authorize a different runtime or ordinary CLI path.
    if !installed.is_absolute()
        || installed.file_name() != Some(OsStr::new(EXE))
        || installed.parent().and_then(Path::file_name) != Some(OsStr::new("libexec"))
    {
        return Err("native stats requires its dedicated installed executable");
    }
    match args.next().as_deref() {
        Some(arg) if arg == OsStr::new(PROBE) && args.next().is_none() => Ok(Request::Probe),
        Some(arg) if arg == OsStr::new("--registry") => {
            let path = args
                .next()
                .map(PathBuf::from)
                .ok_or("missing local registry path")?;
            if path.is_absolute() && args.next().is_none() {
                Ok(Request::Stats(path))
            } else {
                Err("expected exactly --registry /absolute/local/directory")
            }
        }
        _ => Err("expected exactly --registry /absolute/local/directory"),
    }
}

pub(crate) fn reject_ambient(cwd: &Path) -> std::io::Result<()> {
    for name in [".weaver.toml", "stats_templates", "diagnostic_templates"] {
        // A dangling symlink or uncertain state is not proof of absence.
        match std::fs::symlink_metadata(cwd.join(name)) {
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Ok(_) => {
                return Err(std::io::Error::other(format!(
                    "native stats does not accept ambient {name}"
                )));
            }
            Err(error) => return Err(error),
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parse(path: &str, args: &[&str]) -> Result<Request, &'static str> {
        request(Path::new(path), args.iter().map(OsString::from))
    }

    #[test]
    fn exact_role_and_closed_arguments() {
        let role = "/pair/libexec/weaver-native-local-v2-stats";
        assert!(matches!(parse(role, &[PROBE]), Ok(Request::Probe)));
        assert!(matches!(
            parse(role, &["--registry", "/tmp/space Here"]),
            Ok(Request::Stats(path)) if path == Path::new("/tmp/space Here")
        ));
        for args in [
            &[][..],
            &[PROBE, "--more"],
            &["registry", "stats", "--v2"],
            &["serve"],
            &["serve", "--help"],
            &["serve", "--bind", "127.0.0.1:0"],
            &["--registry", "https://example.test/registry"],
            &["--registry", "/a", "--format", "text"],
            &["--registry", "/a", "--config", "/b"],
            &["--registry", "/a", "--output", "/b"],
            &["--registry=/a"],
        ] {
            assert!(parse(role, args).is_err(), "{args:?}");
        }
        for name in [
            "/pair/libexec/weaver",
            "/pair/libexec/weaver-paired-local-v2-stats",
            "/pair/bin/weaver-native-local-v2-stats",
            "libexec/weaver-native-local-v2-stats",
        ] {
            assert!(parse(name, &[PROBE]).is_err(), "{name}");
        }
    }
}
