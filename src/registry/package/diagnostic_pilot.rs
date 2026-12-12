// SPDX-License-Identifier: Apache-2.0

//! Test-only pre-render package warning path. Does not create package outputs.

use super::{publication_uri, CuePackage, DIRECTORY_PUBLICATION, PACKAGE_PROJECTION};
use crate::registry::cue_directory_check::{
    diagnostic_pilot::{attach_requirement_warnings, PROJECTION},
    snapshot_local_with_policy,
};
use sha2::{Digest, Sha256};
use std::{fs, path::Path, process::Command};
use weaver_common::diagnostic::DiagnosticMessages;

fn prepare(path: &Path, uri: &str) -> Result<(CuePackage, DiagnosticMessages), DiagnosticMessages> {
    let uri = publication_uri(uri)?;
    let (snapshot, initial) = snapshot_local_with_policy(
        path,
        true,
        None,
        &[
            PACKAGE_PROJECTION,
            ("publication_uri.cue", &uri),
            DIRECTORY_PUBLICATION,
            PROJECTION,
        ],
        Some("test-only local V2 package diagnostic pilot"),
    )?;
    // Mirror publish_cue's validation and rendering order. A render failure
    // must take precedence over assembling success warnings.
    let extra = snapshot.validate()?;
    let rendered = snapshot.export("publicationWire")?;
    let warnings = attach_requirement_warnings(path, &snapshot, initial, extra)?;
    Ok((rendered, warnings))
}

#[test]
#[ignore = "set WEAVER to pinned Weaver 0.29.0 and place pinned CUE on PATH"]
fn omitted_requirement_matches_stock_package_after_complete_render() {
    let stock = std::path::PathBuf::from(std::env::var_os("WEAVER").expect("set WEAVER"));
    assert!(stock.is_absolute());
    assert_eq!(
        format!("{:x}", Sha256::digest(fs::read(&stock).unwrap())),
        "480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba"
    );
    let tmp = tempfile::tempdir().unwrap();
    let config = tmp.path().join("empty.toml");
    fs::write(&config, "").unwrap();
    let source = tmp.path().join("src");
    fs::create_dir(&source).unwrap();
    let model = source.join("model.yaml");
    let manifest = source.join("manifest.yaml");
    let no_stamp = "schema_url: https://example.test/package-pilot/1.0.0\nstability: stable\n";
    let stamped = format!("file_format: definition_manifest/2.0\n{no_stamp}");
    let fixture = include_str!("../../../cue-native/testdata/events/model.yaml");
    let explicit = fixture.replacen(
        "  - name: app.completed\n",
        "  - name: app.completed\n    requirement_level: recommended\n",
        1,
    );
    assert_ne!(fixture, explicit);
    let uri = "resolved.yaml";

    for (i, (header, body)) in [
        (stamped.as_str(), fixture),
        (no_stamp, fixture),
        (stamped.as_str(), explicit.as_str()),
    ]
    .into_iter()
    .enumerate()
    {
        fs::write(&manifest, header).unwrap();
        fs::write(&model, body).unwrap();
        let stock_out = tmp.path().join(format!("stock-{i}"));
        let output = Command::new(&stock)
            .args(["--quiet", "--config"])
            .arg(&config)
            .args(["registry", "package", "--v2", "-r"])
            .arg(&source)
            .args([
                "--diagnostic-format",
                "json",
                "--resolved-registry-uri",
                uri,
                "-o",
            ])
            .arg(&stock_out)
            .current_dir(tmp.path())
            .output()
            .unwrap();
        assert!(
            output.status.success() && output.stdout.is_empty(),
            "{output:?}"
        );
        let expected: serde_json::Value = serde_json::from_slice(&output.stderr).unwrap();
        let (rendered, warnings) = prepare(&source, uri).unwrap();
        assert_eq!(serde_json::to_value(warnings).unwrap(), expected);
        for (name, bytes) in [
            ("manifest.yaml", rendered.manifest.as_str()),
            ("resolved.yaml", rendered.resolved.as_str()),
        ] {
            let stock_bytes = fs::read_to_string(stock_out.join(name)).unwrap();
            let a: serde_json::Value = serde_saphyr::from_str(bytes).unwrap();
            let b: serde_json::Value = serde_saphyr::from_str(&stock_bytes).unwrap();
            assert_eq!(a, b, "{name}");
        }
        assert_eq!(fs::read_to_string(&model).unwrap(), body);
        assert_eq!(fs::read_to_string(&manifest).unwrap(), header);
    }

    fs::write(&manifest, &stamped).unwrap();
    let dangling = fixture.replace("ref: app.status", "ref: app.absent");
    assert_ne!(fixture, dangling);
    fs::write(&model, dangling).unwrap();
    let refused = match prepare(&source, uri) {
        Ok(_) => panic!("unresolved source was unexpectedly admitted"),
        Err(e) => serde_json::to_value(e).unwrap().to_string(),
    };
    assert!(refused.contains("app.absent"), "{refused}");
    assert!(
        !refused.contains("MissingRequirementLevelWarning"),
        "{refused}"
    );

    fs::write(&model, fixture).unwrap();
    fs::write(
        source.join("registry-policy.cue"),
        "package audit\npackagePolicy: {}\n",
    )
    .unwrap();
    assert!(prepare(&source, uri).is_err());
    fs::remove_file(source.join("registry-policy.cue")).unwrap();
    fs::remove_file(manifest).unwrap();
    assert!(prepare(&source, uri).is_err());
}
