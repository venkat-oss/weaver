// SPDX-License-Identifier: Apache-2.0

//! Freeze one caller-supplied regular CUE file without resolving its name twice.

use rustix::fs::{
    fstat, fstatfs, openat, openat2, FileType, Mode, OFlags, ResolveFlags, CWD, PROC_SUPER_MAGIC,
};
use std::fs::File;
use std::io::{self, Read};
use std::os::fd::{AsFd, AsRawFd, OwnedFd};
use std::path::Path;

const MAX_BYTES: u64 = 4 * 1024 * 1024;

pub(super) fn capture(path: &Path) -> io::Result<String> {
    read_pinned(pin_regular(path)?)
}

fn pin_regular(path: &Path) -> io::Result<OwnedFd> {
    if path.extension().is_none_or(|ext| ext != "cue") {
        return Err(invalid("expected a local .cue model file"));
    }
    pin_regular_at(CWD, path)
}

pub(in crate::registry::check) fn pin_regular_at(
    dir: impl AsFd,
    path: &Path,
) -> io::Result<OwnedFd> {
    // O_PATH avoids opening the user path for I/O (including special files).
    // Without O_NOFOLLOW, NO_SYMLINKS also rejects a final symlink.
    let pin = openat2(
        dir,
        path,
        OFlags::PATH | OFlags::CLOEXEC,
        Mode::empty(),
        ResolveFlags::NO_SYMLINKS | ResolveFlags::NO_MAGICLINKS,
    )?;
    let metadata = fstat(&pin)?;
    if FileType::from_raw_mode(metadata.st_mode) != FileType::RegularFile {
        return Err(invalid("expected a regular CUE model file"));
    }
    Ok(pin)
}

pub(in crate::registry::check) fn read_pinned(pin: OwnedFd) -> io::Result<String> {
    let proc_fds = openat(
        CWD,
        "/proc/self/fd",
        OFlags::PATH | OFlags::DIRECTORY | OFlags::CLOEXEC,
        Mode::empty(),
    )?;
    if fstatfs(&proc_fds)?.f_type != PROC_SUPER_MAGIC {
        return Err(invalid("expected a procfs descriptor directory"));
    }
    let original = fstat(&pin)?;
    let reader = openat(
        &proc_fds,
        pin.as_raw_fd().to_string(),
        OFlags::RDONLY | OFlags::NONBLOCK | OFlags::CLOEXEC,
        Mode::empty(),
    )?;
    let before = fstat(&reader)?;
    if (before.st_dev, before.st_ino) != (original.st_dev, original.st_ino)
        || FileType::from_raw_mode(before.st_mode) != FileType::RegularFile
        || before.st_size < 0
        || before.st_size as u64 > MAX_BYTES
    {
        return Err(invalid(
            "expected the pinned regular CUE model of at most 4 MiB",
        ));
    }

    let file = File::from(reader);
    let mut bytes = Vec::new();
    let bytes_read = (&file).take(MAX_BYTES + 1).read_to_end(&mut bytes)?;
    let after = fstat(&file)?;
    if bytes_read as u64 > MAX_BYTES
        || bytes_read as u64 != before.st_size as u64
        || after.st_size != before.st_size
        || (
            after.st_mtime,
            after.st_mtime_nsec,
            after.st_ctime,
            after.st_ctime_nsec,
        ) != (
            before.st_mtime,
            before.st_mtime_nsec,
            before.st_ctime,
            before.st_ctime_nsec,
        )
    {
        return Err(invalid(
            "CUE model changed during capture or exceeded 4 MiB",
        ));
    }
    // All later evaluation sees the same owned bytes. Metadata checks can
    // reject observed concurrent edits, not prove an atomic content read.
    String::from_utf8(bytes).map_err(|_| invalid("expected a UTF-8 CUE model"))
}

fn invalid(message: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::os::unix::fs::symlink;

    #[test]
    fn pins_old_inode_across_rename_without_opening_replacement() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("model.cue");
        fs::write(&path, "package registry\ndemo: 1\n").unwrap();
        let pinned = pin_regular(&path).unwrap();
        fs::rename(&path, temp.path().join("old")).unwrap();
        symlink("/dev/zero", &path).unwrap();
        assert_eq!(read_pinned(pinned).unwrap(), "package registry\ndemo: 1\n");
        assert!(capture(&path).is_err());
    }

    #[test]
    fn refuses_special_aliased_unbounded_and_invalid_inputs() {
        let temp = tempfile::tempdir().unwrap();
        let source = temp.path().join("model.cue");
        fs::write(&source, "package registry\n").unwrap();
        assert!(capture(&source).is_ok());
        let directory = temp.path().join("directory.cue");
        fs::create_dir(&directory).unwrap();
        assert!(capture(&directory).is_err());
        let alias = temp.path().join("alias");
        symlink(temp.path(), &alias).unwrap();
        assert!(capture(&alias.join("model.cue")).is_err());
        let fifo = temp.path().join("fifo.cue");
        rustix::fs::mknodat(CWD, &fifo, FileType::Fifo, Mode::RUSR | Mode::WUSR, 0).unwrap();
        assert!(capture(&fifo).is_err());
        File::options()
            .write(true)
            .open(&source)
            .unwrap()
            .set_len(MAX_BYTES + 1)
            .unwrap();
        assert!(capture(&source).is_err());
        fs::write(&source, [0xff]).unwrap();
        assert!(capture(&source).is_err());
        let other = temp.path().join("model.txt");
        fs::write(&other, "package registry\n").unwrap();
        assert!(capture(&other).is_err());
    }
}
