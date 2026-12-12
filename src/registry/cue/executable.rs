// SPDX-License-Identifier: Apache-2.0

//! A command factory, shared by intake and snapshot stages. Only the
//! explicitly qualified Linux pilot or its opt-in test binds an executable.

use std::process::Command;

#[derive(Clone)]
pub(in crate::registry) enum CueExecutable {
    Ambient,
    #[cfg(all(
        any(
            test,
            all(
                any(
                    feature = "paired-local-v2-stats",
                    all(
                        feature = "paired-local-v2-stats-native-only",
                        not(any(
                            feature = "legacy-jinja",
                            feature = "legacy-jq",
                            feature = "legacy-rego"
                        ))
                    )
                ),
                target_env = "gnu"
            )
        ),
        target_os = "linux",
        target_arch = "x86_64"
    ))]
    Bound(std::sync::Arc<BoundCue>),
}

impl CueExecutable {
    pub(in crate::registry) fn command(&self, subcommand: &str) -> Command {
        let mut command = match self {
            Self::Ambient => Command::new("cue"),
            #[cfg(all(
                any(
                    test,
                    all(
                        any(
                            feature = "paired-local-v2-stats",
                            all(
                                feature = "paired-local-v2-stats-native-only",
                                not(any(
                                    feature = "legacy-jinja",
                                    feature = "legacy-jq",
                                    feature = "legacy-rego"
                                ))
                            )
                        ),
                        target_env = "gnu"
                    )
                ),
                target_os = "linux",
                target_arch = "x86_64"
            ))]
            Self::Bound(bound) => {
                use std::os::fd::AsRawFd;
                #[cfg(test)]
                bound
                    .trace
                    .lock()
                    .expect("CUE test trace")
                    .push(subcommand.to_owned());
                Command::new(format!("/proc/self/fd/{}", bound.file.as_raw_fd()))
            }
        };
        let _ = command.arg(subcommand);
        command
    }

    pub(in crate::registry) fn is_bound(&self) -> bool {
        match self {
            Self::Ambient => false,
            #[cfg(all(
                any(
                    test,
                    all(
                        any(
                            feature = "paired-local-v2-stats",
                            all(
                                feature = "paired-local-v2-stats-native-only",
                                not(any(
                                    feature = "legacy-jinja",
                                    feature = "legacy-jq",
                                    feature = "legacy-rego"
                                ))
                            )
                        ),
                        target_env = "gnu"
                    )
                ),
                target_os = "linux",
                target_arch = "x86_64"
            ))]
            Self::Bound(_) => true,
        }
    }
}

#[cfg(all(
    any(
        test,
        all(
            any(
                feature = "paired-local-v2-stats",
                all(
                    feature = "paired-local-v2-stats-native-only",
                    not(any(
                        feature = "legacy-jinja",
                        feature = "legacy-jq",
                        feature = "legacy-rego"
                    ))
                )
            ),
            target_env = "gnu"
        )
    ),
    target_os = "linux",
    target_arch = "x86_64"
))]
pub(in crate::registry) use bound::BoundCue;

#[cfg(all(
    any(
        test,
        all(
            any(
                feature = "paired-local-v2-stats",
                all(
                    feature = "paired-local-v2-stats-native-only",
                    not(any(
                        feature = "legacy-jinja",
                        feature = "legacy-jq",
                        feature = "legacy-rego"
                    ))
                )
            ),
            target_env = "gnu"
        )
    ),
    target_os = "linux",
    target_arch = "x86_64"
))]
mod bound {
    use super::CueExecutable;
    use rustix::fs::{
        fchmod, fcntl_add_seals, fstat, memfd_create, open, FileType, MemfdFlags, Mode, OFlags,
        SealFlags,
    };
    use sha2::{Digest, Sha256};
    use std::fs::File;
    use std::io::{self, Read, Seek, SeekFrom};
    use std::path::Path;
    use std::sync::Arc;
    #[cfg(test)]
    use std::sync::Mutex;

    const PIN: &str = "b1e73b13d87ed1812de7626108324600f478b9b862bc926f9a360ffd01d19297";
    const MAX_BYTES: u64 = 32 * 1024 * 1024;

    pub(in crate::registry) struct BoundCue {
        pub(super) file: File,
        #[cfg(test)]
        pub(super) trace: Mutex<Vec<String>>,
    }

    impl CueExecutable {
        // The profile supplies its real current_exe(), never a user-selected
        // program, PATH entry, or a receipt claim.
        pub(in crate::registry) fn bind_sibling(weaver: &Path) -> io::Result<Self> {
            let parent = weaver
                .parent()
                .filter(|_| weaver.is_absolute())
                .ok_or_else(|| io::Error::other("expected an absolute paired Weaver executable"))?;
            let sidecar = parent.join("cue");
            let source = open(
                &sidecar,
                OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC,
                Mode::empty(),
            )?;
            let metadata = fstat(&source)?;
            if FileType::from_raw_mode(metadata.st_mode) != FileType::RegularFile
                || metadata.st_size <= 0
                || metadata.st_size as u64 > MAX_BYTES
            {
                return Err(io::Error::other(
                    "paired CUE must be a bounded regular file",
                ));
            }
            let mut file = File::from(memfd_create(
                "weaver-pinned-cue",
                MemfdFlags::CLOEXEC | MemfdFlags::ALLOW_SEALING | MemfdFlags::EXEC,
            )?);
            let copied = io::copy(&mut File::from(source).take(MAX_BYTES + 1), &mut file)?;
            if copied == 0 || copied > MAX_BYTES {
                return Err(io::Error::other("paired CUE copy exceeded its size bound"));
            }
            fchmod(&file, Mode::RUSR | Mode::XUSR)?;
            fcntl_add_seals(
                &file,
                SealFlags::WRITE | SealFlags::SHRINK | SealFlags::GROW | SealFlags::SEAL,
            )?;
            let _ = file.seek(SeekFrom::Start(0))?;
            let mut hash = Sha256::new();
            let mut bytes = [0; 64 * 1024];
            loop {
                let count = file.read(&mut bytes)?;
                if count == 0 {
                    break;
                }
                hash.update(&bytes[..count]);
            }
            if format!("{:x}", hash.finalize()) != PIN {
                return Err(io::Error::other(
                    "paired CUE digest does not match the compiled executable pin",
                ));
            }
            Ok(Self::Bound(Arc::new(BoundCue {
                file,
                #[cfg(test)]
                trace: Mutex::new(Vec::new()),
            })))
        }

        #[cfg(test)]
        pub(in crate::registry) fn launch_trace(&self) -> Vec<String> {
            match self {
                Self::Ambient => panic!("a bound CUE test runner was required"),
                Self::Bound(bound) => bound.trace.lock().expect("CUE test trace").clone(),
            }
        }
    }
}
