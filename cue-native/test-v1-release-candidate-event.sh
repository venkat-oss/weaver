#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
: "${WEAVER_SEMCONV_V140:?set pinned OpenTelemetry semantic conventions fixture checkout}"
exec python3 - <<'PY'
import copy
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile

pinned = "7fe537301d17919af7d7eb65b32e9be35da2c497"
semconv = os.environ["WEAVER_SEMCONV_V140"]
stock = os.environ.get("WEAVER", "weaver")
cue = os.environ.get("CUE", "cue")
candidate = os.environ.get("WEAVER_CLI")
assert subprocess.check_output([stock, "--version"]) == b"weaver 0.29.0\n"
cases = {
    "feature-events.yaml": ("feature-flags/events.yaml",
                            "194ea66e48268caf321592a885d7bef9f0940287d105572f3396661af3bcc074"),
    "feature-attributes.yaml": ("feature-flags/registry.yaml",
                                "c6a1970c3e1cc792374c1b226f10d863876b2dd6262c92b17df72e5dd14cf7e6"),
    "error-attributes.yaml": ("error/registry.yaml",
                              "2821f855ea3bc28bb6851dd4e11e51956878d991e1c7c9c781cd0fb5a2eeaa68"),
}

def get_source(path, digest):
    data = subprocess.check_output(["git", "-C", semconv, "show", f"{pinned}:model/{path}"])
    assert hashlib.sha256(data).hexdigest() == digest
    return data

def run(*args, check=True):
    result = subprocess.run(args, capture_output=True, timeout=90)
    if check:
        assert result.returncode == 0, result
    return result

def normalize(wire):
    catalog = wire["attribute_catalog"]
    assert len({json.dumps(row, sort_keys=True) for row in catalog}) == len(catalog)
    projected = copy.deepcopy(wire)
    projected["attribute_catalog"] = sorted(catalog, key=lambda x: json.dumps(x, sort_keys=True))
    projected["registry"]["attributes"] = [catalog[i] for i in wire["registry"]["attributes"]]
    for side in ("registry", "refinements"):
        for event in projected[side]["events"]:
            for ref in event["attributes"]:
                index = ref.pop("base")
                assert 0 <= index < len(catalog)
                ref["attribute"] = catalog[index]
    return projected

with tempfile.TemporaryDirectory(prefix="weaver-release-candidate-event-") as work:
    root = Path(work)
    model = root / "model"
    model.mkdir()
    for name, (path, digest) in cases.items():
        (model / name).write_bytes(get_source(path, digest))
    files = [model / name for name in cases]
    (model / "manifest.yaml").write_text(
        "file_format: definition_manifest/2.0\nschema_url: https://example.test/feature/1.0.0\nstability: development\n")
    config = root / "empty.toml"
    config.touch()
    publication = root / "publication.cue"
    publication.write_text('package registry\npublication: {schema_url: "https://example.test/feature/1.0.0", stability: "development"}\n')
    legacy = root / "legacy"
    native = root / "native"
    checked = run(stock, "--quiet", "--config", config, "registry", "package", "-r", model, "--v2",
                  "--skip-policies", "--diagnostic-format", "json", "-o", legacy, "--resolved-registry-uri", "resolved.yaml")
    assert not checked.stdout and not checked.stderr, checked
    imported = root / "authored-and-canonical.cue"
    imported.write_bytes(run("./cue-native/import-mixed.sh", "--with-sources", *files).stdout)
    if candidate:
        run(candidate, "--quiet", "--config", config, "registry", "package", "--v2", "--skip-policies",
            "--diagnostic-format", "json", "--cue-file", imported, "--cue-file", publication,
            "-o", native, "--resolved-registry-uri", "resolved.yaml")
    else:
        run("./cue-native/package.sh", native, imported, publication)
    assert (legacy / "manifest.yaml").read_bytes() == (native / "manifest.yaml").read_bytes()
    expected, actual = [
        normalize(json.loads(run(cue, "export", path / "resolved.yaml").stdout)) for path in (legacy, native)
    ]
    assert expected == actual
    event, = actual["registry"]["events"]
    refinement, = actual["refinements"]["events"]
    assert refinement == {"id": "feature_flag.evaluation", **event}
    assert event["stability"] == "release_candidate" and len(event["attributes"]) == 10
    assert len(actual["registry"]["attributes"]) == 10 and len(actual["attribute_catalog"]) == 12
    sidecar = json.loads(run(cue, "export", imported, "-e", "mixedInputSources").stdout)
    for index, name in enumerate(cases):
        authored = json.loads(run(cue, "export", model / name).stdout)
        assert sidecar[index]["definition"] == authored
    wrong = run("./cue-native/import-mixed.sh", "--with-sources", *files[:-1], check=False)
    assert wrong.returncode == 1 and not wrong.stdout and b"error.type" in wrong.stderr, wrong

    # A well-formed V1 body has no equivalent canonical V2 event projection.
    # Expanding stability does not authorize dropping the authored body.
    body = root / "browser-events.yaml"
    body.write_bytes(get_source("browser/events.yaml",
                                "6e3f86d981c8cd0eb274496ac8a3306a081389e84736b64259f3867f18b82cc1"))
    wrong = run("./cue-native/import-mixed.sh", "--with-sources", body, check=False)
    assert wrong.returncode == 1 and not wrong.stdout and b"legacy_event_body_unrepresentable_v2" in wrong.stderr, wrong

print("Verified pristine V1 release-candidate event stock manifest and decoded V2 package parity.")
PY
