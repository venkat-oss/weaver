#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")"
exec python3 - <<'PY'
import hashlib
import json
import os
from pathlib import Path
import runpy
import subprocess
from tempfile import TemporaryDirectory

here = Path.cwd()
oracle = runpy.run_path("staged-dependency-payload-oracle.py")
stock = oracle["executable"](os.environ.get("WEAVER", "weaver"))
cue = oracle["executable"](os.environ.get("CUE", "cue"))
assert oracle["file_sha"](stock) == oracle["LOCK"]["STOCK"]
assert subprocess.check_output([cue, "version"], text=True).splitlines()[0] == "cue version v0.17.1"
schema = "https://example.test/privacy/1.0.0"
model = here / "testdata/v2-privacy-sensitivity/model.yaml"
authored = model.read_bytes()
source_sha = hashlib.sha256(authored).hexdigest()

def cue_export(*args):
    return subprocess.check_output([cue, "export", *args], timeout=20)

def decode(package):
    return tuple(oracle["decode"](cue, package / file) for file in ("manifest.yaml", "resolved.yaml"))

with TemporaryDirectory(prefix="weaver-v2-privacy-sensitivity-") as tmp:
    work = Path(tmp)
    cfg = work / "weaver.toml"
    cfg.touch()
    source = work / "source"
    source.mkdir()
    yaml_model = source / "model.yaml"
    yaml_model.write_bytes(authored)
    (source / "manifest.yaml").write_text(
        f"file_format: definition_manifest/2.0\nschema_url: {schema}\nstability: stable\n")
    publication = work / "publication.cue"
    publication.write_text(
        f'package registry\npublication: {{schema_url: "{schema}", stability: "stable"}}\n')

    def package_stock(registry, output):
        result = subprocess.run([stock, "--quiet", "--config", cfg, "registry", "package", "--v2",
            "--skip-policies", "-r", registry, "--resolved-registry-uri", "resolved.yaml",
            "-o", output, "--diagnostic-format", "json", "--diagnostic-stdout"],
            cwd=work, timeout=25, capture_output=True)
        assert result.returncode == 0, result

    def facts(wire):
        catalog = wire["attribute_catalog"]
        public = {catalog[index]["key"]: catalog[index] for index in wire["registry"]["attributes"]}
        if public:
            assert "annotations" not in public["lab.absent"]
            assert public["lab.blank"]["annotations"] == {"privacy_sensitivity": ""}
            assert public["lab.annotated"]["annotations"] == {
                "code_generation": {"exclude": False}, "privacy_sensitivity": "PII"}
        byname = {row["name"]: [catalog[slot["base"]] for slot in row["attributes"]]
                  for row in wire["registry"]["metrics"]}
        if "lab.empty" in byname:
            tagged, = byname["lab.empty"]
            assert tagged["annotations"] == {"privacy_sensitivity": "PII", "code_generation": {"exclude": False}}
        enum = next(attr for attr in byname["lab.metric"] if attr["key"] == "lab.enum")
        members = enum["type"]["members"]
        assert [row["id"] for row in members] == ["z", "a", "j", "b"]
        assert members[0]["value"] == 9007199254740993
        assert members[0]["annotations"] == {"privacy_sensitivity": "PII + PHI"}
        assert members[1]["value"] == "" and members[1]["annotations"] == {"privacy_sensitivity": ""}
        assert members[2]["value"] is True and members[2]["annotations"] == {}
        assert members[3]["value"] == "b" and "annotations" not in members[3]

    reference = work / "stock"
    package_stock(source, reference)
    source_modules = [here / "registry.cue", here / "import-v2.cue", yaml_model, "-l", "source:"]
    typed_source = json.loads(cue_export(*source_modules, "-e", "source"))
    assert typed_source["attributes"][0]["annotations"] == {"privacy_sensitivity": ""}
    authored_enum = typed_source["attributes"][2]["type"]["members"]
    assert "value" not in authored_enum[-1] and "annotations" not in authored_enum[-1]
    canonical = work / "model.cue"
    canonical.write_bytes(b"package registry\nregistry: " + cue_export(*source_modules, "-e", "registry"))
    registry = json.loads(cue_export(here / "registry.cue", canonical, publication, "-e", "resolvedRegistry"))
    assert registry["attributes"]["local"]["lab.annotated"]["annotations"]["privacy_sensitivity"] == "PII"
    assert registry["metrics"]["lab.empty"]["attributes"]["lab.annotated"]["annotations"]["privacy_sensitivity"] == "PII"
    native = work / "native"
    subprocess.run([here / "package.sh", native, canonical, publication], check=True, timeout=25,
                   env=dict(os.environ, CUE=str(cue)))
    assert decode(reference) == decode(native)
    facts(decode(native)[1])

    states = []
    for label, producer in (("stock", reference), ("native", native)):
        downstream = work / f"downstream-{label}"
        downstream.mkdir()
        (downstream / "manifest.yaml").write_text(
            "file_format: definition_manifest/2.0\nschema_url: https://example.test/consumer/1.0.0\n"
            f"dependencies:\n  - schema_url: {schema}\n    registry_path: {producer}\n")
        (downstream / "model.yaml").write_text(
            "file_format: definition/2\nimports:\n  metrics: [lab.metric, lab.empty]\n")
        artifact = work / f"read-{label}"
        package_stock(downstream, artifact)
        decoded = decode(artifact)
        facts(decoded[1])
        states.append(decoded)
    assert states[0] == states[1]

    # A supported enum annotation must also survive the stock diagnostic's
    # object display. The pinned package checkout supplies the actual rule
    # when present; the core reproduction is not network dependent.
    if packages := os.getenv("WEAVER_PACKAGES"):
        external = subprocess.check_output([
            "git", "-C", packages, "show",
            "40f160908195fe8042daeaddfdc6e7e2036aa986:policies/check/naming_conventions/reference_attributes.rego",
        ], timeout=20)
        refile = work / "reference_attributes.rego"
        refile.write_bytes(external)
        ref_source = work / "ref"
        ref_source.mkdir()
        ref_model = ref_source / "model.yaml"
        ref_model.write_bytes(authored.replace(b"lab.enum", b"lab.enum_ref"))
        reference_findings = subprocess.run([
            stock, "--quiet", "--config", cfg, "registry", "check", "--v2", "-r", ref_source,
            "-p", refile, "--diagnostic-format", "json", "--diagnostic-stdout",
        ], cwd=work, capture_output=True, timeout=25)
        assert reference_findings.returncode == 1, reference_findings
        stock_findings = [{k: v for k, v in row["error"]["violation"].items()
                           if k != "type" and v is not None}
                          for row in json.loads(reference_findings.stdout) if "violation" in row["error"]]
        ref_cue = work / "ref.cue"
        ref_cue.write_bytes(b"package registry\nregistry: " + cue_export(
            here / "registry.cue", here / "import-v2.cue", ref_model, "-l", "source:", "-e", "registry"))
        policy = work / "ref-policy.cue"
        policy.write_text("package registry\npackagePolicy: reference_attributes: true\n")
        findings = json.loads(cue_export(here / "registry.cue", here / "materialized.cue",
            here / "package-policy.cue", ref_cue, policy, "-e", "packageFindings"))
        assert len(findings) == 2 and sorted(findings, key=lambda row: row["id"]) == sorted(
            stock_findings, key=lambda row: row["id"])

    # The unrelated attribute-only upgrade witness does not support this
    # definition metadata and must not silently discard it.
    attr_source = work / "attribute-only"
    attr_source.mkdir()
    (attr_source / "manifest.yaml").write_bytes((source / "manifest.yaml").read_bytes())
    (attr_source / "model.yaml").write_bytes(authored.split(b"\nmetrics:", 1)[0] + b"\n")
    act = work / "attr-stock"
    package_stock(attr_source, act)
    manifest, wire = decode(act)
    staged = work / "attr-read.cue"
    staged.write_text("package registry\nprobeManifest: " + json.dumps(manifest)
        + "\nprobeWire: " + json.dumps(wire))
    attempt = subprocess.run([cue, "export", here / "registry.cue", here / "read-attribute-upgrade.cue",
        staged, "-e", "(#AttributeOnlyPackage & {manifest: probeManifest, resolved: probeWire}).snapshot"],
        timeout=20, capture_output=True)
    assert attempt.returncode != 0 and b"privacy_sensitivity" in attempt.stderr, attempt

    for replacement, want in (
        (b"privacy_sensitivity: 17", b"privacy_sensitivity"),
        (b"unqualified_privacy: PII", b"unqualified_privacy"),
    ):
        wrong = work / "invalid.yaml"
        wrong.write_bytes(authored.replace(b"privacy_sensitivity: PII\n", replacement + b"\n", 1))
        result = subprocess.run([cue, "export", here / "registry.cue", here / "import-v2.cue",
            wrong, "-l", "source:", "-e", "registry"], timeout=20, capture_output=True)
        assert result.returncode != 0 and not result.stdout and want in result.stderr, result
    # A use-site override is out of scope; it is not silently dropped.
    forged = work / "forged.cue"
    assert canonical.read_bytes().count(b'"privacy_sensitivity": "PII"') == 1
    forged.write_bytes(canonical.read_bytes().replace(
         b'"privacy_sensitivity": "PII"', b'"privacy_sensitivity": 17'))
    refusal = work / "refused"
    invalid = subprocess.run([here / "package.sh", refusal, forged, publication], timeout=25,
                             capture_output=True, env=dict(os.environ, CUE=str(cue)))
    assert invalid.returncode != 0 and b"privacy_sensitivity" in invalid.stderr
    assert not refusal.exists() and not list(work.glob(".weaver-cue.*"))
    bad_use = work / "unsupported-use.yaml"
    bad_use.write_bytes(authored.replace(b'ref: lab.annotated, annotations: {}',
        b'ref: lab.annotated, annotations: {privacy_sensitivity: unauthorized}'))
    rejected = subprocess.run([cue, "export", here / "registry.cue", here / "import-v2.cue",
        bad_use, "-l", "source:", "-e", "registry"], timeout=20, capture_output=True)
    assert rejected.returncode != 0 and not rejected.stdout and b"privacy_sensitivity" in rejected.stderr
    # An explicit tag equal to the local owner is the no-new-slot lane.
    asserted = work / "asserted"
    asserted.mkdir()
    (asserted / "manifest.yaml").write_bytes((source / "manifest.yaml").read_bytes())
    same_source = authored.replace(b'ref: lab.annotated, annotations: {}',
        b'ref: lab.annotated, annotations: {privacy_sensitivity: PII}')
    (asserted / "model.yaml").write_bytes(same_source)
    same_modules = [here / "registry.cue", here / "import-v2.cue",
                    asserted / "model.yaml", "-l", "source:"]
    raw_same = json.loads(cue_export(*same_modules, "-e", "source"))
    metric = next(m for m in raw_same["metrics"] if m["name"] == "lab.empty")
    assert metric["attributes"][0]["annotations"] == {"privacy_sensitivity": "PII"}
    same_canonical = work / "same.cue"
    same_canonical.write_bytes(b"package registry\nregistry: " + cue_export(*same_modules, "-e", "registry"))
    same_native = work / "same-native"
    same_stock = work / "same-stock"
    package_stock(asserted, same_stock)
    subprocess.run([here / "package.sh", same_native, same_canonical, publication], check=True, timeout=25,
                   env=dict(os.environ, CUE=str(cue)))
    assert decode(same_stock) == decode(same_native) == decode(reference)

    if engine_free := os.getenv("WEAVER_ENGINE_FREE_CLI"):
        cli = Path(engine_free).resolve(strict=True)
        def built_package(input_dir, target):
            return subprocess.run([cli, "--quiet", "--config", cfg, "registry", "package",
                "--v2", "-r", input_dir, "--diagnostic-format", "json",
                "--resolved-registry-uri", "resolved.yaml", "-o", target],
                cwd=work, capture_output=True, timeout=35)
        cli_equal = work / "built-owner-equal"
        ran = built_package(asserted, cli_equal)
        assert ran.returncode == 0 and not ran.stdout, ran
        assert decode(cli_equal) == decode(same_stock)
        changed = work / "changed-tag"
        changed.mkdir()
        (changed / "manifest.yaml").write_bytes((source / "manifest.yaml").read_bytes())
        (changed / "model.yaml").write_bytes(same_source.replace(
            b'ref: lab.annotated, annotations: {privacy_sensitivity: PII}',
            b'ref: lab.annotated, annotations: {privacy_sensitivity: "PII + PHI"}', 1))
        built_refusal = work / "built-refusal"
        rejected = built_package(changed, built_refusal)
        assert rejected.returncode != 0 and not rejected.stdout and not built_refusal.exists(), rejected
        assert b"qualified stock wire catalog" in rejected.stderr, rejected
        print("Built raw V2 metric privacy: admitted owner-equal wire; distinct tag withheld without writes.")


    for label, source_variant, base_variant in (
        ("map", same_source.replace(b'{ref: lab.annotated, annotations: {privacy_sensitivity: PII}}',
            b'{ref: lab.annotated, requirement_level: recommended, annotations: {privacy_sensitivity: PII}}'),
            authored.replace(b'{ref: lab.annotated, annotations: {}}',
            b'{ref: lab.annotated, requirement_level: recommended}')),
        ("empty-scalar", same_source.replace(b'privacy_sensitivity: PII\n', b'privacy_sensitivity: ""\n').replace(b'privacy_sensitivity: PII}}', b'privacy_sensitivity: ""}}'),
            authored.replace(b'privacy_sensitivity: PII\n', b'privacy_sensitivity: ""\n').replace(b'privacy_sensitivity: PII}}', b'privacy_sensitivity: ""}}')),
    ):
        variants = []
        for name, body in (("asserted", source_variant), ("inherit", base_variant)):
            variant = work / (label + "-" + name + ".yaml")
            variant.write_bytes(body)
            variants.append(cue_export(here / "registry.cue", here / "import-v2.cue",
                                       variant, "-l", "source:", "-e", "registry"))
        if label == "map":
            assert json.loads(variants[0]) == json.loads(variants[1])
        else:
            assert json.loads(variants[0])["metrics"]["lab.empty"]["attribute_entries"][0]["ref"] == "lab.annotated"
    for label, replacement, expected in (
        ("missing", b'{ref: lab.missing, annotations: {privacy_sensitivity: PII}}', b"exact local definition"),
        ("absent", b'{ref: lab.absent, annotations: {privacy_sensitivity: ""}}', b"qualified stock wire catalog"),
        ("group", b'{ref: lab.annotated, annotations: {privacy_sensitivity: PII}}\n      - {ref_group: lab.any}',
         b"without groups"),
    ):
        reject = work / (label + ".yaml")
        reject.write_bytes(same_source.replace(b'{ref: lab.annotated, annotations: {privacy_sensitivity: PII}}',
                                               replacement))
        result = subprocess.run([cue, "export", here / "registry.cue", here / "import-v2.cue",
                                 reject, "-l", "source:", "-e", "registry"], timeout=20, capture_output=True)
        assert result.returncode != 0 and not result.stdout and expected in result.stderr, (label, result)
    assert hashlib.sha256(yaml_model.read_bytes()).hexdigest() == source_sha
print("V2 privacy strings preserve definition inheritance, enum order, and stock package/readback semantics.")
PY
