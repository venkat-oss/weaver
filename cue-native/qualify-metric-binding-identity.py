#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Stock/CUE check and no-write package gate for exact metric-name selection."""
from hashlib import file_digest
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
PIN = "718ecade92682ae8366ec9e632db4b58ee29656e"
PINS = (
    "480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba",
    "b1e73b13d87ed1812de7626108324600f478b9b862bc926f9a360ffd01d19297",
)
SELECTED = "demo.frontend.duration"
PREFIX_PEER = "demo.frontend.duration.server"
OTHER = "demo.backend.duration"
WRONG_REQUIREMENT = "demo.background.duration"
ATTR = "demo.request.id"
ID = "request_identifier_required"
MESSAGE = "Request identifier must not be required."
URI = "https://example.test/metrics/1.0.0"


def main(stock, cue, *native):
    for path, digest in zip((stock, cue), PINS, strict=True):
        with path.open("rb") as f:
            assert file_digest(f, "sha256").hexdigest() == digest
    with tempfile.TemporaryDirectory(prefix="weaver-metric-binding-identity-") as t:
        root = Path(t)
        env = {k: v for k, v in os.environ.items() if not k.startswith("WEAVER_")}
        env.update(HOME=t, PATH=f"{cue.parent}:{env['PATH']}", CUE_REGISTRY="none",
                   CUE_CACHE_DIR=f"{t}/cache", CUE=str(cue), NO_COLOR="1",
                   GOMAXPROCS="2", GOMEMLIMIT="350MiB")
        cfg = root/"weaver.toml"
        cfg.touch()
        source = root/"source"
        source.mkdir()
        rules = root/"policy"
        rules.mkdir()
        rego = rules/"identity.rego"
        authored = source/"model.yaml"
        fixture = {
            "file_format": "definition/2",
            "attributes": [dict(key=ATTR, type="string", brief="Request identifier.", stability="stable")],
            "metrics": [
                dict(name=name, instrument="histogram", brief="Request duration.",
                     stability="stable", unit="s", requirement_level="recommended",
                     attributes=[{"ref": ATTR, "requirement_level": req}])
                for name, req in ((SELECTED, "required"), (PREFIX_PEER, "required"),
                                  (OTHER, "required"), (WRONG_REQUIREMENT, "recommended"))
            ],
        }
        authored.write_text(json.dumps(fixture))
        (source/"manifest.yaml").write_text(json.dumps(dict(
            file_format="definition_manifest/2.0", schema_url=URI, stability="stable")))
        model = root/"model.cue"
        policy = root/"policy.cue"
        publication = root/"publication.cue"
        publication.write_text(f'package registry\npublication: {{schema_url: "{URI}", stability: "stable"}}\n')
        previous = root/"previous-package-policy.cue"
        previous.write_bytes(subprocess.check_output(["git", "-C", HERE, "show",
                                                      f"{PIN}:cue-native/package-policy.cue"]))
        no_write = root/"require-policy-clear.cue"
        no_write.write_text("package registry\npackageFindings: []\n")
        core = HERE/"registry.cue"
        new_policy = HERE/"package-policy.cue"
        canonical_files = (core, HERE/"materialized.cue", model, publication, policy)
        evidence = {}

        def run(*args, status=0):
            p = subprocess.run(args, env=env, cwd=root, capture_output=True, timeout=30)
            assert p.returncode == status, (args, p)
            return p

        def command(binary, cmd, *args, status=0):
            return run(binary, "--quiet", "--config", cfg, "registry", cmd,
                       "--v2", "--diagnostic-format", "json", *args, status=status)

        def diagnostics(result):
            assert not result.stdout
            return sorted(({
                k: v for k, v in row["error"]["violation"].items() if k != "type" and v is not None
            } for row in json.loads(result.stderr or b"[]") if "violation" in row["error"]),
                key=lambda row: row["signal_name"])

        model.write_bytes(b"package registry\nregistry: "+run(
            cue, "export", core, HERE/"import-v2.cue", authored, "-l", "source:", "-e", "registry").stdout)

        def set_policy(*, name=None, instrument=None, extra=None):
            selector = dict(kind="metric_binding", attribute=ATTR, requirement="required")
            if name is not None:
                selector["metric_name"] = name
            if instrument is not None:
                selector["instrument"] = instrument
            selector.update(extra or {})
            configured = {ID: dict(select=selector,
                                   diagnostic=dict(level="violation", message=MESSAGE))}
            policy.write_text("package registry\npackagePolicy: rules: " + json.dumps(configured))
            pred = "" if name is None else f"  metric.name == {json.dumps(name)}\n"
            if instrument is not None:
                pred += f"  metric.instrument == {json.dumps(instrument)}\n"
            rego.write_text(f'''package after_resolution
import rego.v1
deny contains finding if {{
  some metric in input.registry.metrics
{pred}  some binding in metric.attributes
  binding.key == "{ATTR}"
  binding.requirement_level == "required"
  finding := {{
    "id": "{ID}", "level": "violation", "message": "{MESSAGE}",
    "signal_type": "metric", "signal_name": metric.name,
    "context": {{"attr": binding.key}},
  }}
}}
''')

        cases = (
            ("exact", SELECTED, "histogram", [SELECTED]),
            ("neighbor", PREFIX_PEER, None, [PREFIX_PEER]),
            ("wrong-requirement", WRONG_REQUIREMENT, "histogram", []),
            ("wrong-instrument", SELECTED, "counter", []),
            ("not-substring", "demo.frontend", None, []),
            ("not-glob", "demo.*", None, []),
            ("omitted", None, "histogram", [OTHER, SELECTED, PREFIX_PEER]),
        )
        selected_rego = None
        for label, name, instrument, wanted in cases:
            set_policy(name=name, instrument=instrument)
            if label == "exact":
                selected_rego = rego.read_text()
            stock_check = command(stock, "check", "-r", source, "-p", rules, status=int(bool(wanted)))
            expected = diagnostics(stock_check)
            assert [r["signal_name"] for r in expected] == wanted
            assert diagnostics(command(stock, "check", "-r", source)) == []
            before = run(cue, "vet", "-c", *canonical_files, previous, status=int(name is not None))
            if name is not None:
                assert b"metric_name" in before.stderr and not before.stdout
            assert not run(cue, "vet", "-c", *canonical_files, new_policy).stdout
            actual = run(cue, "export", *canonical_files, new_policy, "-e", "packageFindings")
            assert json.loads(actual.stdout) == expected
            for bin in native:
                assert diagnostics(command(bin, "check", "--cue-file", model, "--cue-file", publication,
                                           "--cue-policy-file", policy, status=int(bool(wanted)))) == expected
            evidence[label] = expected

        def stock_package(output, status):
            return command(stock, "package", "-r", source, "-p", rules, "-o", output,
                           "--resolved-registry-uri", "resolved.yaml", status=status)

        def pure_package(output, status):
            # Explicit non-mutating policy gate travels inside the same CUE
            # evaluation as the package inputs; package.sh is unchanged.
            return run(HERE/"package.sh", output, model, publication, policy, HERE/"materialized.cue",
                       new_policy, no_write, status=status)

        for label, pack in (("stock", stock_package), ("cue", pure_package)):
            set_policy(name=SELECTED)
            fresh = root/f"{label}-denied"
            denied = pack(fresh, 1)
            assert not denied.stdout and not fresh.exists()
            if label == "stock":
                assert diagnostics(denied) == evidence["exact"]
            else:
                assert b"packageFindings" in denied.stderr
            assert not list(root.glob(".weaver-cue.*"))
            set_policy(name=WRONG_REQUIREMENT)
            assert not pack(root/f"{label}-allowed", 0).stdout

        for leaf in ("manifest.yaml", "resolved.yaml"):
            assert json.loads(run(cue, "export", root/"stock-allowed"/leaf).stdout) == json.loads(
                run(cue, "export", root/"cue-allowed"/leaf).stdout)
        for i, bin in enumerate(native):
            def cli_package(output, status):
                return command(bin, "package", "--cue-file", model, "--cue-file", publication,
                               "--cue-policy-file", policy, "--resolved-registry-uri", "resolved.yaml",
                               "-o", output, status=status)
            set_policy(name=SELECTED)
            destination = root/f"cli-{i}-denied"
            assert diagnostics(cli_package(destination, 1)) == evidence["exact"] and not destination.exists()
            set_policy(name=WRONG_REQUIREMENT)
            destination = root/f"cli-{i}-allowed"
            assert not cli_package(destination, 0).stdout
            for leaf in ("manifest.yaml", "resolved.yaml"):
                assert json.loads(run(cue, "export", destination/leaf).stdout) == json.loads(
                    run(cue, "export", root/"stock-allowed"/leaf).stdout)

        for label, extra in (("empty", {"metric_name": ""}), ("type", {"metric_name": ["x"]}),
                             ("unknown", {"metric_prefix": "demo."})):
            set_policy(extra=extra)
            refusal = run(cue, "vet", "-c", *canonical_files, new_policy, status=1)
            assert not refusal.stdout and b"packagePolicy" in refusal.stderr
            destination = root/f"invalid-{label}"
            assert not pure_package(destination, 1).stdout and not destination.exists()
            evidence[label] = "refused before publication"
        assert not list(root.glob(".weaver-cue.*"))
        print(json.dumps({"cases": evidence, "fixture": fixture, "native_binaries": len(native),
                          "stock_and_cue_package_gate": True, "oracle_rego": selected_rego}, sort_keys=True))


if __name__ == "__main__":
    main(*(Path(v).resolve() for v in sys.argv[1:]))
