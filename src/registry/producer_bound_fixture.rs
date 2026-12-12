// SPDX-License-Identifier: Apache-2.0

//! Linux-only, test-only physical artifact intake for the producer-bound
//! metric-refinement fixture. No CLI route, artifact writer, or legacy fallback.

use rustix::fs::{
    fstat, fstatfs, openat, openat2, FileType, Mode, OFlags, ResolveFlags, CWD, PROC_SUPER_MAGIC,
};
use sha2::{Digest, Sha256};
use std::collections::BTreeSet;
use std::fs::{self, File};
use std::io::{self, Read};
use std::os::fd::{AsRawFd, OwnedFd};
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::process::Command;

const MAX_DOCUMENT_BYTES: u64 = 64 * 1024;
const CARRIER: &str = "https://consumer.example.com/schemas/1.0.0";
const LEAF: &str = "https://server.example.com/schemas/1.0.0";

const CONTRACTS: [(&str, &str); 5] = [
    (
        "registry.cue",
        include_str!("../../cue-native/registry.cue"),
    ),
    (
        "staged-dependency-graph.cue",
        include_str!("../../cue-native/staged-dependency-graph.cue"),
    ),
    (
        "staged-dependency-payload.cue",
        include_str!("../../cue-native/staged-dependency-payload.cue"),
    ),
    (
        "deep-metric-refinement-proof.cue",
        include_str!(
            "../../cue-native/testdata/producer-bound-refinement/deep-metric-refinement-proof.cue"
        ),
    ),
    (
        "producer-bound-refinement.cue",
        include_str!(
            "../../cue-native/testdata/producer-bound-refinement/producer-bound-refinement.cue"
        ),
    ),
];

/// Fixed positions and roles for the six separately reviewed assets.
/// Artifact locators and independently reviewed digests do not share a
/// parser or struct. No request-file deserializer can construct these pins.
#[derive(Clone)]
struct FixtureDocuments<T> {
    root_manifest: T,
    root_definition: T,
    carrier_manifest: T,
    carrier_wire: T,
    leaf_manifest: T,
    leaf_wire: T,
}

struct ReviewedPins(FixtureDocuments<[u8; 32]>);

struct OpenedArtifact {
    /// O_PATH descriptor pins the inode before reading; no special file has
    /// been opened for I/O. Kept alive while following the kernel fd link.
    pin: OwnedFd,
    identity: (u64, u64),
    length: u64,
}

struct ArtifactRoot {
    directory: OwnedFd,
    proc_fds: OwnedFd,
    seen: BTreeSet<(u64, u64)>,
}

impl ArtifactRoot {
    fn open(reviewed_root: &Path) -> io::Result<Self> {
        if !reviewed_root.is_absolute() {
            return Err(invalid("expected an absolute reviewed artifact root"));
        }
        let directory = openat2(
            CWD,
            reviewed_root,
            OFlags::PATH | OFlags::DIRECTORY | OFlags::CLOEXEC,
            Mode::empty(),
            ResolveFlags::NO_SYMLINKS | ResolveFlags::NO_MAGICLINKS,
        )?;
        let proc_fds = openat(
            CWD,
            "/proc/self/fd",
            OFlags::PATH | OFlags::DIRECTORY | OFlags::CLOEXEC,
            Mode::empty(),
        )?;
        if fstatfs(&proc_fds)?.f_type != PROC_SUPER_MAGIC {
            return Err(invalid("expected a procfs descriptor directory"));
        }
        Ok(Self {
            directory,
            proc_fds,
            seen: BTreeSet::new(),
        })
    }

    fn open_regular(&mut self, location: &Path) -> io::Result<OpenedArtifact> {
        // Path::components alone normalizes away some aliases. Reject them
        // before the kernel also fences the relative resolution.
        let locator = location.as_os_str().as_bytes();
        if locator
            .split(|b| *b == b'/')
            .any(|part| matches!(part, b"" | b"." | b".."))
        {
            return Err(invalid("expected a normalized relative artifact path"));
        }
        let pin = openat2(
            &self.directory,
            location,
            OFlags::PATH | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            Mode::empty(),
            ResolveFlags::BENEATH
                | ResolveFlags::NO_SYMLINKS
                | ResolveFlags::NO_MAGICLINKS
                | ResolveFlags::NO_XDEV,
        )?;
        let st = fstat(&pin)?;
        if FileType::from_raw_mode(st.st_mode) != FileType::RegularFile
            || st.st_size <= 0
            || st.st_size as u64 > MAX_DOCUMENT_BYTES
        {
            return Err(invalid("expected a nonempty bounded regular artifact"));
        }
        let identity = (st.st_dev as u64, st.st_ino as u64);
        if !self.seen.insert(identity) {
            return Err(invalid("artifact inode reused across fixture roles"));
        }
        Ok(OpenedArtifact {
            pin,
            identity,
            length: st.st_size as u64,
        })
    }

    fn read_opened(&self, opened: OpenedArtifact, pin: &[u8; 32]) -> io::Result<String> {
        // No user path is resolved again, including after a rename. The
        // controlled procfs reference reopens the already pinned inode only.
        let read_fd = openat(
            &self.proc_fds,
            opened.pin.as_raw_fd().to_string(),
            OFlags::RDONLY | OFlags::NONBLOCK | OFlags::CLOEXEC,
            Mode::empty(),
        )?;
        let st = fstat(&read_fd)?;
        if (st.st_dev as u64, st.st_ino as u64) != opened.identity
            || FileType::from_raw_mode(st.st_mode) != FileType::RegularFile
        {
            return Err(invalid(
                "read descriptor no longer identifies the pinned regular inode",
            ));
        }
        let mut bytes = Vec::with_capacity(opened.length as usize);
        let captured = File::from(read_fd)
            .take(MAX_DOCUMENT_BYTES + 1)
            .read_to_end(&mut bytes)? as u64;
        if captured != opened.length || captured > MAX_DOCUMENT_BYTES {
            return Err(invalid(
                "captured artifact length changed or exceeded limit",
            ));
        }
        let observed: [u8; 32] = Sha256::digest(&bytes).into();
        if observed != *pin {
            return Err(invalid(
                "captured artifact SHA-256 disagrees with reviewed pin",
            ));
        }
        String::from_utf8(bytes).map_err(|_| invalid("expected exact UTF-8 artifact bytes"))
    }

    fn freeze_one(&mut self, path: &Path, pin: &[u8; 32]) -> io::Result<String> {
        let artifact = self.open_regular(path)?;
        self.read_opened(artifact, pin)
    }

    fn freeze_reviewed_yaml(&mut self, path: &Path, pin: &[u8; 32]) -> io::Result<String> {
        // The expected pin is from review, not from this read. The parser
        // receives the exact owned UTF-8 buffer after size/digest checks.
        let frozen = self.freeze_one(path, pin)?;
        strict_reviewed_package_yaml(&frozen)?;
        Ok(frozen)
    }
}

// This deliberately narrow grammar is for independently reviewed package
// intake only; normal authored YAML, stats/check/package and serde-saphyr
// defaults are unchanged. A successful parser result never becomes output.
fn strict_reviewed_package_yaml(frozen: &str) -> io::Result<()> {
    if frozen.is_empty() || frozen.len() as u64 > MAX_DOCUMENT_BYTES {
        return Err(invalid(
            "reviewed package YAML must be nonempty and bounded",
        ));
    }
    if frozen.contains(['\u{feff}', '\u{0085}', '\u{2028}', '\u{2029}']) {
        return Err(invalid(
            "reviewed package YAML rejects BOM and ambiguous line separators",
        ));
    }
    // Reject explicit document markers, including marker-only lines and
    // marker+comment. A marker-like string in an indented text block is
    // data. Split CR/LF so a CR-only document boundary is not missed.
    for line in frozen.split(['\n', '\r']) {
        if ["---", "..."].iter().any(|marker| {
            line.strip_prefix(*marker)
                .is_some_and(|rest| rest.is_empty() || rest.as_bytes()[0].is_ascii_whitespace())
        }) {
            return Err(invalid(
                "reviewed package YAML rejects explicit document markers",
            ));
        }
    }
    let mut budget = serde_saphyr::Budget::default();
    budget.max_aliases = 0;
    budget.max_anchors = 0;
    budget.max_documents = 1;
    budget.max_events = 4096;
    budget.max_depth = 32;
    let mut options = serde_saphyr::Options::default();
    options.duplicate_keys = serde_saphyr::DuplicateKeyPolicy::Error;
    options.merge_keys = serde_saphyr::MergeKeyPolicy::Error;
    options.reject_unsupported_tags = true;
    options.strict_indentation = true;
    options.budget = Some(budget);
    let parsed: serde_json::Value =
        serde_saphyr::from_slice_with_options(frozen.as_bytes(), options).map_err(|err| {
            io::Error::new(
                io::ErrorKind::InvalidData,
                format!("reviewed package YAML rejected: {err}"),
            )
        })?;
    if !parsed.is_object() {
        return Err(invalid("reviewed package YAML requires one root mapping"));
    }
    Ok(())
}

struct FrozenFixture(FixtureDocuments<String>);

impl FrozenFixture {
    fn acquire(
        root: &Path,
        paths: &FixtureDocuments<PathBuf>,
        pins: &ReviewedPins,
    ) -> io::Result<Self> {
        let mut root = ArtifactRoot::open(root)?;
        let pins = &pins.0;
        Ok(Self(FixtureDocuments {
            root_manifest: root.freeze_reviewed_yaml(&paths.root_manifest, &pins.root_manifest)?,
            root_definition: root
                .freeze_reviewed_yaml(&paths.root_definition, &pins.root_definition)?,
            carrier_manifest: root
                .freeze_reviewed_yaml(&paths.carrier_manifest, &pins.carrier_manifest)?,
            carrier_wire: root.freeze_reviewed_yaml(&paths.carrier_wire, &pins.carrier_wire)?,
            leaf_manifest: root.freeze_reviewed_yaml(&paths.leaf_manifest, &pins.leaf_manifest)?,
            leaf_wire: root.freeze_reviewed_yaml(&paths.leaf_wire, &pins.leaf_wire)?,
        }))
    }

    fn check(self, mut trusted_cue_export: Command) -> io::Result<Vec<u8>> {
        // This evaluation stage is private, created *after* every raw
        // artifact has been captured and verified by the Rust adapter.
        let stage = tempfile::tempdir()?;
        for (name, source) in CONTRACTS {
            fs::write(stage.path().join(name), source)?;
            let _ = trusted_cue_export.arg(name);
        }
        let raw = self.0;
        let input = serde_json::to_vec(&serde_json::json!({
            "root_manifest": raw.root_manifest,
            "root_definition": raw.root_definition,
            "packages": {
                CARRIER: {"manifest": raw.carrier_manifest, "wire": raw.carrier_wire},
                LEAF: {"manifest": raw.leaf_manifest, "wire": raw.leaf_wire},
            }
        }))
        .map_err(io::Error::other)?;
        fs::write(stage.path().join("frozen.json"), input)?;
        let out = trusted_cue_export
            .current_dir(stage.path())
            .env("CUE_REGISTRY", "none")
            .env("CUE_CACHE_DIR", stage.path().join("cue-cache"))
            .args([
                "frozen.json",
                "-l",
                "producerFixtureRaw:",
                "-e",
                "producerBoundRefinementReport",
            ])
            .output()?;
        if !out.status.success() {
            return Err(io::Error::other(format!(
                "producer-bound CUE check failed: {}",
                String::from_utf8_lossy(&out.stderr).trim()
            )));
        }
        let report: serde_json::Value =
            serde_json::from_slice(&out.stdout).map_err(io::Error::other)?;
        if report["scope"] != "pinned-local-fixture-report"
            || report["proof"]["publication_admitted"] != false
        {
            return Err(invalid(
                "CUE result is not the held check-only fixture report",
            ));
        }
        Ok(out.stdout)
    }
}

fn check_fixture(
    reviewed_root: &Path,
    paths: &FixtureDocuments<PathBuf>,
    reviewed_pins: &ReviewedPins,
    build_trusted_export: impl FnOnce() -> Command,
) -> io::Result<Vec<u8>> {
    let bytes = FrozenFixture::acquire(reviewed_root, paths, reviewed_pins)?;
    bytes.check(build_trusted_export())
}

fn invalid(message: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message)
}

#[cfg(test)]
mod tests {
    use super::*;
    use rustix::fs::mkfifoat;
    use std::cell::Cell;
    use std::os::unix::fs::symlink;

    fn digest(bytes: &[u8]) -> [u8; 32] {
        Sha256::digest(bytes).into()
    }

    fn hex_pin(value: &str) -> [u8; 32] {
        assert_eq!(value.len(), 64);
        std::array::from_fn(|i| u8::from_str_radix(&value[i * 2..i * 2 + 2], 16).expect("hex pin"))
    }

    // Independent reviewed fixture identities, not computed from the
    // request's files. Mirror the frozen fixture contract, not runtime
    // deployment authority.
    fn fixture_pins() -> ReviewedPins {
        let values = [
            "89a6713f9de1a802f0d1050a876c6936711fc90575a59505871eac8017cbf98f",
            "96bc3220c26137a86e2ecfa10378fe788ab823cb2208d207bbe4668cd2849b00",
            "f6ff54503e448e293f5862ca0eef0298b563e05ac5664bfb1822d52d8fd25606",
            "b68503b61bcab3c94618a1ead76e862c8b7035068d4480d0337c260cc0e0550a",
            "01b8406d5b47440bb26cc346e7e13e7951fbab7a1df5cedaad3386f5020e40fc",
            "3867a9ee25bd864f3d2846ea2536af5ec48d8a829d88ceb0c8cf071bef78ed4f",
        ]
        .map(hex_pin);
        let [root_manifest, root_definition, carrier_manifest, carrier_wire, leaf_manifest, leaf_wire] =
            values;
        ReviewedPins(FixtureDocuments {
            root_manifest,
            root_definition,
            carrier_manifest,
            carrier_wire,
            leaf_manifest,
            leaf_wire,
        })
    }

    fn fixture_locators() -> FixtureDocuments<PathBuf> {
        FixtureDocuments {
            root_manifest: "root/manifest.yaml".into(),
            root_definition: "root/registry.yaml".into(),
            carrier_manifest: "carrier/manifest.yaml".into(),
            carrier_wire: "carrier/resolved.yaml".into(),
            leaf_manifest: "leaf/manifest.yaml".into(),
            leaf_wire: "leaf/resolved.yaml".into(),
        }
    }

    fn copy_fixture(source: &Path, target: &Path, paths: &FixtureDocuments<PathBuf>) {
        for path in [
            &paths.root_manifest,
            &paths.root_definition,
            &paths.carrier_manifest,
            &paths.carrier_wire,
            &paths.leaf_manifest,
            &paths.leaf_wire,
        ] {
            let dest = target.join(path);
            fs::create_dir_all(dest.parent().expect("fixture path parent"))
                .expect("fixture parent");
            let _ = fs::copy(source.join(path), dest).expect("copy pinned fixture");
        }
    }

    #[test]
    #[ignore = "explicit Linux openat2/procfs host qualification"]
    fn inode_is_pinned_even_if_file_and_ancestor_are_renamed() {
        let tmp = tempfile::tempdir().expect("tempdir");
        let root_path = tmp.path().join("trusted");
        fs::create_dir_all(root_path.join("nested")).expect("create fixture dir");
        fs::write(root_path.join("nested/payload"), b"trusted").expect("write fixture");
        let mut root = ArtifactRoot::open(&root_path).expect("secure open");
        let pin = root
            .open_regular(Path::new("nested/payload"))
            .expect("pin inode");

        fs::rename(root_path.join("nested"), root_path.join("retired")).expect("move parent");
        fs::create_dir(root_path.join("nested")).expect("replacement parent");
        fs::write(root_path.join("nested/payload"), b"impostor").expect("replace known name");
        fs::rename(
            root_path.join("retired/payload"),
            root_path.join("retired/moved"),
        )
        .expect("move original name");

        assert_eq!(
            root.read_opened(pin, &digest(b"trusted"))
                .expect("read retained inode"),
            "trusted"
        );
        assert_eq!(
            fs::read(root_path.join("nested/payload")).expect("path substitution"),
            b"impostor"
        );
    }

    #[test]
    #[ignore = "explicit Linux openat2/procfs host qualification"]
    fn same_inode_overwrite_growth_and_bad_utf8_are_refused() {
        let tmp = tempfile::tempdir().expect("tempdir");
        let mut root = ArtifactRoot::open(tmp.path()).expect("open root");
        fs::write(tmp.path().join("one"), b"original").expect("write fixture");
        let mark = root.open_regular(Path::new("one")).expect("pin inode");
        fs::write(tmp.path().join("one"), b"tampered").expect("mutate inode in place");
        let err = root.read_opened(mark, &digest(b"original")).unwrap_err();
        assert!(
            err.to_string().contains("disagrees with reviewed pin"),
            "{err}"
        );

        fs::write(tmp.path().join("two"), b"short").expect("write fixture");
        let mark = root.open_regular(Path::new("two")).expect("pin inode");
        fs::write(
            tmp.path().join("two"),
            vec![b'a'; MAX_DOCUMENT_BYTES as usize + 1],
        )
        .expect("grow after open");
        let err = root.read_opened(mark, &digest(b"short")).unwrap_err();
        assert!(
            err.to_string().contains("length changed or exceeded limit"),
            "{err}"
        );

        fs::write(tmp.path().join("three"), [0xff]).expect("write bad UTF-8");
        let err = root
            .freeze_one(Path::new("three"), &digest(&[0xff]))
            .unwrap_err();
        assert!(err.to_string().contains("expected exact UTF-8"));
    }

    #[test]
    #[ignore = "explicit Linux openat2/procfs host qualification"]
    fn relative_scope_and_file_types_are_fenced() {
        let tmp = tempfile::tempdir().expect("tempdir");
        let root_path = tmp.path().join("trusted");
        fs::create_dir_all(root_path.join("nested")).expect("create root");
        fs::write(root_path.join("nested/item"), b"valid").expect("fixture");
        symlink(root_path.join("nested/item"), root_path.join("file-link")).expect("file link");
        symlink(root_path.join("nested"), root_path.join("dir-link")).expect("directory link");
        symlink(&root_path, tmp.path().join("root-alias")).expect("root symlink");
        fs::hard_link(root_path.join("nested/item"), root_path.join("inode-alias"))
            .expect("hardlink");
        mkfifoat(CWD, root_path.join("named-pipe"), Mode::RUSR | Mode::WUSR).expect("FIFO");
        fs::write(
            root_path.join("large"),
            vec![b'x'; MAX_DOCUMENT_BYTES as usize + 1],
        )
        .expect("oversize");
        assert!(ArtifactRoot::open(&tmp.path().join("root-alias")).is_err());
        let mut root = ArtifactRoot::open(&root_path).expect("open root");
        for rejected in [
            "",
            ".",
            "nested/./item",
            "nested//item",
            "nested/item/",
            "../item",
            "nested/../nested/item",
            "/etc/hostname",
            "file-link",
            "dir-link/item",
            "nested",
            "named-pipe",
            "large",
        ] {
            assert!(
                root.open_regular(Path::new(rejected)).is_err(),
                "accepted: {rejected}"
            );
        }
        assert_eq!(
            root.freeze_one(Path::new("nested/item"), &digest(b"valid"))
                .expect("first role"),
            "valid"
        );
        assert!(root.open_regular(Path::new("inode-alias")).is_err());
    }

    #[test]
    #[ignore = "requires pinned stock producer fixture and trusted CUE executable"]
    fn stock_graph_uses_original_snapshot_and_rejects_stale_slot_before_process_creation() {
        let fixture = PathBuf::from(
            std::env::var_os("WEAVER_TEST_PRODUCER_FIXTURE").expect("stock fixture dir"),
        );
        let cue =
            PathBuf::from(std::env::var_os("WEAVER_TEST_PRODUCER_CUE").expect("trusted test CUE"));
        let paths = fixture_locators();
        let pins = fixture_pins();
        assert_eq!(
            digest(&fs::read(&cue).expect("trusted CUE test binary")),
            hex_pin("b1e73b13d87ed1812de7626108324600f478b9b862bc926f9a360ffd01d19297")
        );
        let evaluator = || {
            let mut cmd = Command::new(&cue);
            let _ = cmd.arg("export");
            cmd
        };
        let baseline = check_fixture(&fixture, &paths, &pins, evaluator)
            .expect("CUE reads acquired stock fixture");
        let parsed: serde_json::Value = serde_json::from_slice(&baseline).expect("parse report");
        assert_eq!(
            parsed["proof"]["metric_refinements"]
                .as_array()
                .expect("refinements")
                .len(),
            2
        );
        assert_eq!(
            parsed["proof"]["metric_refinements"][0]["metric"]["attributes"]["server.address"]
                ["brief"],
            "Server address."
        );
        assert_eq!(
            parsed["proof"]["metric_refinements"][1]["metric"]["attributes"]["server.address"]
                ["brief"],
            "Different brief"
        );

        let altered = tempfile::tempdir().expect("mutable attack fixture");
        copy_fixture(&fixture, altered.path(), &paths);
        let before_replace =
            FrozenFixture::acquire(altered.path(), &paths, &pins).expect("freeze good artifacts");
        let wire = altered.path().join(&paths.carrier_wire);
        let original = fs::read_to_string(&wire).expect("carrier wire");
        let (prefix, counter) = original
            .split_once("  - name: consumer.request.count\n")
            .expect("counter row");
        let tampered = format!(
            "{prefix}  - name: consumer.request.count\n{}",
            counter.replacen("    - base: 0\n", "    - base: 1\n", 1)
        );
        assert_eq!(
            tampered
                .bytes()
                .zip(original.bytes())
                .filter(|(x, y)| x != y)
                .count(),
            1
        );
        fs::write(wire, &tampered).expect("change same-key same-owner slot in input pathname");
        assert_eq!(
            before_replace
                .check(evaluator())
                .expect("evaluate only frozen bytes"),
            baseline
        );

        let calls = Cell::new(0);
        let error = check_fixture(altered.path(), &paths, &pins, || {
            calls.set(calls.get() + 1);
            evaluator()
        })
        .unwrap_err();
        assert!(
            error.to_string().contains("disagrees with reviewed pin"),
            "{error}"
        );
        assert_eq!(calls.get(), 0, "unexpected creation of evaluator");
        assert_eq!(
            fs::read_dir(altered.path())
                .expect("inspect no visible effects")
                .count(),
            3
        );
        assert_eq!(
            fs::read_to_string(altered.path().join(&paths.carrier_wire)).expect("no overwrite"),
            tampered
        );
        // Successful CUE output is itself the pinned-stock canonical
        // report, compared by the independent stock differential outside Rust.
        if let Some(dest) = std::env::var_os("WEAVER_TEST_PRODUCER_REPORT") {
            fs::write(dest, baseline).expect("save test evidence only");
        }
    }

    #[test]
    #[ignore = "explicit reviewed producer roles + pinned stock/CUE fixture"]
    fn reviewed_producer_roles_survive_relocation_but_cannot_be_reassigned() {
        let fixture = PathBuf::from(
            std::env::var_os("WEAVER_TEST_PRODUCER_FIXTURE").expect("stock fixture dir"),
        );
        let cue =
            PathBuf::from(std::env::var_os("WEAVER_TEST_PRODUCER_CUE").expect("trusted test CUE"));
        assert_eq!(
            digest(&fs::read(&cue).expect("trusted CUE test binary")),
            hex_pin("b1e73b13d87ed1812de7626108324600f478b9b862bc926f9a360ffd01d19297")
        );
        let paths = fixture_locators();
        let pins = fixture_pins();
        let evaluator_builds = Cell::new(0);
        let evaluator = || {
            evaluator_builds.set(evaluator_builds.get() + 1);
            let mut cmd = Command::new(&cue);
            let _ = cmd.arg("export");
            cmd
        };
        let baseline =
            check_fixture(&fixture, &paths, &pins, evaluator).expect("reviewed stock baseline");
        assert_eq!(evaluator_builds.replace(0), 1);

        // Change approved locators and materialization order without changing
        // the exact bytes attached to any role. A pathname is not a producer.
        let moved = tempfile::tempdir().expect("relocated fixture");
        let relocation = FixtureDocuments {
            root_manifest: "06.data".into(),
            root_definition: "05.data".into(),
            carrier_manifest: "04.data".into(),
            carrier_wire: "03.data".into(),
            leaf_manifest: "02.data".into(),
            leaf_wire: "01.data".into(),
        };
        for (old, new) in [
            (&paths.leaf_wire, &relocation.leaf_wire),
            (&paths.leaf_manifest, &relocation.leaf_manifest),
            (&paths.carrier_wire, &relocation.carrier_wire),
            (&paths.carrier_manifest, &relocation.carrier_manifest),
            (&paths.root_definition, &relocation.root_definition),
            (&paths.root_manifest, &relocation.root_manifest),
        ] {
            let _ = fs::copy(fixture.join(old), moved.path().join(new))
                .expect("copy exact frozen bytes");
        }
        let relocated = check_fixture(moved.path(), &relocation, &pins, evaluator)
            .expect("role-stable relocation is valid");
        assert_eq!(relocated, baseline);
        assert_eq!(evaluator_builds.replace(0), 1);
        println!("Exact role bytes relocated/reverse materialized: byte-identical check report.");

        let mut reassign = relocation.clone();
        std::mem::swap(&mut reassign.carrier_manifest, &mut reassign.leaf_manifest);
        std::mem::swap(&mut reassign.carrier_wire, &mut reassign.leaf_wire);
        let early = check_fixture(moved.path(), &reassign, &pins, evaluator).unwrap_err();
        assert!(
            early.to_string().contains("disagrees with reviewed pin"),
            "{early}"
        );
        assert_eq!(
            evaluator_builds.replace(0),
            0,
            "role mismatch must not construct evaluator"
        );
        println!("Swap provider paths under original reviewed pins: Rust refusal, zero evaluator builds.");

        // Simulate an incorrectly reissued review pairing the role swap
        // with matching artifact digests. Rust checks content identity
        // against that supplied review; it does not get to invent CUE's
        // canonical producer-role authority. The fixed CUE pin contract
        // must reject the swapped pair before returning a report.
        let mut misissued = ReviewedPins(pins.0.clone());
        std::mem::swap(
            &mut misissued.0.carrier_manifest,
            &mut misissued.0.leaf_manifest,
        );
        std::mem::swap(&mut misissued.0.carrier_wire, &mut misissued.0.leaf_wire);
        let result = check_fixture(moved.path(), &reassign, &misissued, evaluator);
        let late = result.unwrap_err();
        assert_eq!(
            evaluator_builds.replace(0),
            1,
            "review/digest now passes Rust acquisition"
        );
        assert!(
            late.to_string().contains("CUE check failed")
                && late
                    .to_string()
                    .contains("SHA-256 disagrees with trusted pin"),
            "{late}",
        );
        assert_eq!(
            fs::read_dir(moved.path())
                .expect("inspect no report/output files")
                .count(),
            6
        );
        println!(
            "Swap provider paths AND matching review pins: fixed CUE authority refuses, no report."
        );

        // A more local failure: reissue just the swapped wire pins while
        // keeping both original manifest roles. Correct manifest identity
        // does not rescue a byte-incorrect wire for the role.
        let mut cross_pair = relocation.clone();
        std::mem::swap(&mut cross_pair.carrier_wire, &mut cross_pair.leaf_wire);
        let mut mismatched_pairs = ReviewedPins(pins.0.clone());
        std::mem::swap(
            &mut mismatched_pairs.0.carrier_wire,
            &mut mismatched_pairs.0.leaf_wire,
        );
        let split =
            check_fixture(moved.path(), &cross_pair, &mismatched_pairs, evaluator).unwrap_err();
        let message = split.to_string();
        assert!(
            message.contains("CUE check failed")
                && message.contains("trusted pin")
                && message.contains(" wire"),
            "{split}"
        );
        assert_eq!(evaluator_builds.get(), 1);
        assert_eq!(
            fs::read_dir(moved.path())
                .expect("inspect no report/output files")
                .count(),
            6
        );
        println!(
            "Cross-pair wires with reissued wire pins: fixed CUE authority refuses, no report."
        );
    }

    #[test]
    #[ignore = "explicit Linux openat2/procfs stock parser qualification"]
    fn reviewed_but_ambiguous_yaml_stops_at_first_role_before_evaluator() {
        let fixture = PathBuf::from(
            std::env::var_os("WEAVER_TEST_PRODUCER_FIXTURE").expect("stock fixture dir"),
        );
        let paths = fixture_locators();
        let accepted = fs::read(fixture.join(&paths.root_manifest)).expect("exact original root");
        assert_eq!(digest(&accepted), fixture_pins().0.root_manifest);
        let scratch = tempfile::tempdir().expect("test root");
        let root_role = scratch.path().join(&paths.root_manifest);
        fs::create_dir(root_role.parent().unwrap()).expect("root role path");
        let calls = Cell::new(0);
        let evaluator = || {
            calls.set(calls.get() + 1);
            Command::new("/never-invoked-reviewed-package-test")
        };
        // Pre-pinned reviewer mistake scenarios. The expected digest for each
        // complete fixture was calculated from the reviewed source bytes
        // before creating the candidate request/path, never from intake.
        let cases = [
            (
                "trailing garbage after explicit end",
                b"...\n]\n".as_slice(),
                "26076e01bc305d430cb8ff040a5c809d4214a77eb8b6e9d10f6df7a358b486aa",
                "explicit document markers",
            ),
            (
                "anchor and alias",
                b"left: &shared plain\nright: *shared\n",
                "23417242241196b9eac567fb566e9b3cf4dc1f8c59a1aad8952e867e551cc91e",
                "YAML rejected:",
            ),
            (
                "duplicate even though identical",
                b"schema_url: https://deep-consumer.example.com/schemas/1.0.0\n",
                "d33e3297269e78afa211cfcd867174a6287c880f88cd63fcf083cf10b21be634",
                "YAML rejected:",
            ),
            (
                "merge key",
                b"new: {<<: {old: 1}}\n",
                "3331eaec9be38b16c2cbf114c0993ffabfd116d3082cbf5db873e47b7729a29f",
                "YAML rejected:",
            ),
            (
                "unsupported tag",
                b"new: !weaver value\n",
                "c7e12c0992ff154cafb1d314169c9e712bc71f1c7eedc738dd97cf3b66839369",
                "YAML rejected:",
            ),
            (
                "second explicit document",
                b"---\nother: shape\n",
                "dbef3e7eb63ba0bfceb47f43e5c52100d1829d7a6f45012bac6c9d3480ca38d8",
                "explicit document markers",
            ),
            (
                "CR-only marker and tail",
                b"...\r]\r",
                "99a25b508df3be2767cf48770599cfebfdc90501ae3c92742fe682e658acbd1b",
                "explicit document markers",
            ),
            (
                "ambiguous line separator",
                "new: value\u{0085}...\n".as_bytes(),
                "8c43ab6bb830781f204125ce1d19e586d46252d515ca874a15b4139ee389a402",
                "ambiguous line separators",
            ),
        ];
        for (name, suffix, expected, diagnostic) in cases {
            let candidate = [accepted.as_slice(), suffix].concat();
            let reviewed_pin = hex_pin(expected);
            assert_eq!(digest(&candidate), reviewed_pin, "{name}");
            fs::write(&root_role, &candidate).expect("stage candidate bytes");
            let before = fs::metadata(&root_role).expect("root role metadata");
            let original_pins = fixture_pins();
            let mut fixture_review = fixture_pins();
            fixture_review.0.root_manifest = reviewed_pin;

            // Original authority rejects before the parser, even though the
            // new bytes also violate the restricted review syntax.
            let not_reviewed = check_fixture(scratch.path(), &paths, &original_pins, evaluator)
                .unwrap_err()
                .to_string();
            assert!(
                not_reviewed.contains("SHA-256 disagrees with reviewed pin"),
                "{not_reviewed}"
            );
            assert!(!not_reviewed.contains("package YAML"), "{not_reviewed}");

            // Pretend the reviewer granted the new digest. No second role is
            // present: parse failure must win before touching later inputs.
            let strict =
                check_fixture(scratch.path(), &paths, &fixture_review, evaluator).unwrap_err();
            assert_eq!(
                strict.kind(),
                io::ErrorKind::InvalidData,
                "{name}, {strict}"
            );
            assert!(strict.to_string().contains(diagnostic), "{name}, {strict}");
            assert_eq!(calls.get(), 0, "no evaluator/emit on {name}");
            assert!(!scratch.path().join(&paths.root_definition).exists());
            assert_eq!(fs::read_dir(scratch.path()).unwrap().count(), 1);
            assert_eq!(
                fs::read_dir(root_role.parent().unwrap()).unwrap().count(),
                1
            );
            assert_eq!(fs::read(&root_role).unwrap(), candidate);
            #[cfg(unix)]
            {
                use std::os::unix::fs::MetadataExt;
                assert_eq!(before.ino(), fs::metadata(&root_role).unwrap().ino());
            }
            println!("reviewed but ambiguous {name}: no later read or evaluator");
        }

        // With the approved unambiguous root the next missing file becomes
        // the first failure. This control detects accidental unconditional
        // refusal independent of parse contents.
        fs::write(&root_role, accepted).expect("restore reviewed root");
        assert_eq!(
            check_fixture(scratch.path(), &paths, &fixture_pins(), evaluator)
                .unwrap_err()
                .kind(),
            io::ErrorKind::NotFound
        );
        assert_eq!(calls.get(), 0);
    }

    #[test]
    fn reviewed_yaml_mapping_and_scalar_boundaries_are_explicit() {
        for accepted in [
            "exact: 9007199254740993\n",
            "note: |\n  ---\n  ...\n",
            "subject: ...words\n",
        ] {
            strict_reviewed_package_yaml(accepted).expect("valid bounded mapping");
        }
        for rejected in [
            "",
            "scalar",
            "[one, two]\n",
            "null\n",
            "--- # explicit\nx: 1\n",
            "\u{feff}x: 1\n",
        ] {
            assert!(
                strict_reviewed_package_yaml(rejected).is_err(),
                "{rejected:?}"
            );
        }
    }
}
