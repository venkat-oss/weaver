#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Qualify typed resolution, not execution of the obsolete string-leaf policy."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile

SOURCE = Path(__file__).resolve().parent
PIN = "40f160908195fe8042daeaddfdc6e7e2036aa986"
PACKAGE = "policies/check/entity_associations"
CASES = {
    "valid_entity_association": [{"type": "known.entity"}],
    "nested_entity_association": [{"all_of": [
        {"type": "known.entity"}, {"one_of": [{"type": "other.entity"}, {"type": "known.entity"}]},
    ]}],
}
PIN_URL = "https://example.test/schemas/1.0.0"


def require(condition, message):
    if not condition:
        raise ValueError(message)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def qualify_association(row, stock, native, cue, corpus, fixture, evidence):
    """Require positive wire evidence and an actual chained rejection control."""
    name = fixture.name
    require(name in CASES and row["status"] == 0 and row["findings"] == 0,
            f"{name}: scope or locked expectations changed")
    require(json.loads((fixture / "expected-diagnostic-output.json").read_bytes()) == [],
            f"{name}: fixture was no longer a zero-finding case")
    target = evidence / row["id"]
    target.mkdir(parents=True)
    tools = target / "bin"
    tools.mkdir()
    (tools / "cue").symlink_to(cue)
    env = {**os.environ, "NO_COLOR": "1",
           "PATH": str(tools) + os.pathsep + os.environ.get("PATH", os.defpath)}
    env.pop("UPDATE_EXPECTED", None)
    evidence_rows = []

    def run(label, args, expected=0):
        argv = list(map(str, args))
        res = subprocess.run(argv, cwd=target, env=env, capture_output=True, timeout=60)
        for stream, data in (("stdout", res.stdout), ("stderr", res.stderr)):
            (target / f"{label}.{stream}").write_bytes(data)
        evidence_rows.append({"id": label, "argv": argv, "exit": res.returncode,
                              "stdout_sha256": sha(res.stdout), "stderr_sha256": sha(res.stderr)})
        (target / "process.json").write_text(json.dumps(evidence_rows, indent=2) + "\n")
        require(res.returncode == expected and not res.stderr,
                f"{name}: {label}: expected exit {expected}, got {res.returncode}: "
                f"{res.stdout!r} {res.stderr!r}")
        return res.stdout

    (target / "weaver.toml").write_text("# Deliberately empty; no host configuration.\n")
    (target / "publication.cue").write_text(
        f'package registry\npublication: {{schema_url: "{PIN_URL}", stability: "stable"}}\n'
    )
    native_report = ["--diagnostic-format", "json", "--diagnostic-stdout"]
    report = [*native_report, "--diagnostic-template", corpus / "diagnostic_templates"]
    base_cli = ["--quiet", "--config", "weaver.toml", "registry"]
    fixture_model = fixture / "current/model.yaml"
    require(sorted(p.name for p in fixture_model.parent.iterdir()) == ["model.yaml"],
            f"{name}: fixture has unsupported extra input")
    pkg = fixture.parent.parent
    # Stock emits warnings in addition to the policy result. Keep those bytes
    # as their own stock evidence; native imports an already typed definition.
    stock_stdout = run("stock-check", [stock, *base_cli, "check", "--v2",
                        "-r", fixture_model.parent, "-p", pkg, *report])
    stock_warnings = json.loads(stock_stdout)
    require(len(stock_warnings) == row["diagnostic_rows"] and all(
        d["diagnostic"].get("severity") == "Warning"
        and not d.get("error", {}).get("violation") for d in stock_warnings
    ), f"{name}: stock warnings or findings changed")

    def import_model(label, model):
        decoded = run(f"{label}-import", [cue, "export", SOURCE / "registry.cue",
                      SOURCE / "import-v2.cue", model, "-l", "source:", "-e", "registry"])
        (target / f"{label}.json").write_bytes(decoded)
        run(f"{label}-format", [cue, "import", "-p", "registry", "-l", "registry:",
                               f"{label}.json", "-o", f"{label}.cue"])

    def association(wire, registry=False):
        metrics = wire["registry"]["metrics"] if registry else wire["metrics"]
        matching = [m for m in metrics if m["name"] == "my.metric"]
        require(len(matching) == 1, f"{name}: expected one qualified metric")
        return matching[0]["entity_associations"]

    def stock_source(label, contents):
        d = target / label
        d.mkdir()
        (d / "model.yaml").write_bytes(contents)
        (d / "manifest.yaml").write_text(
            f"file_format: definition_manifest/2.0\nschema_url: {PIN_URL}\nstability: stable\n"
        )
        return d

    pack = ["package", "--v2", "--skip-policies", "--resolved-registry-uri", "resolved.yaml"]
    check = ["check", "--v2", "--skip-policies"]
    source_model = fixture_model.read_bytes()
    good = stock_source("good-stock-source", source_model)
    run("stock-package", [stock, *base_cli, *pack, "-r", good, "-o", "stock-out", *report])
    expected_wire = json.loads(run("stock-wire", [cue, "export", "stock-out/resolved.yaml"]))
    require(association(expected_wire, registry=True) == CASES[name],
            f"{name}: stock no longer preserves the exact typed ordered expression")
    import_model("current", fixture_model)
    expected_projection = run("typed-projection", [cue, "export", SOURCE / "registry.cue",
                              SOURCE / "materialized.cue", "current.cue", "-e", "materialized"])
    require(association(json.loads(expected_projection)) == CASES[name],
            f"{name}: CUE erased or changed association shape")
    if native:
        out = run("native-check", [native, *base_cli, *check, "--cue-file", "current.cue", *native_report])
        require(not out, f"{name}: native check emitted unexpected diagnostics")
        run("native-package", [native, *base_cli, *pack, "--cue-file", "current.cue",
                              "--cue-file", "publication.cue", "-o", "native-out", *native_report])
        emitted_wire = json.loads(run("native-wire", [cue, "export", "native-out/resolved.yaml"]))
        require(association(emitted_wire, registry=True) == CASES[name],
                f"{name}: native package did not preserve ordered typed leaves")

    # Use the same required nested negative for both rows, so neither row can
    # become green merely because a CLI silently ignored its association data.
    nested = pkg / "tests/nested_entity_association/current/model.yaml"
    original = nested.read_bytes()
    old = b"              - other.entity\n"
    require(original.count(old) == 1, "could not locate one nested leaf to mutate")
    bad = stock_source("bad-stock-source", original.replace(old, b"              - absent.entity\n"))
    import_model("bad", bad / "model.yaml")
    diag = run("stock-negative-check", [stock, *base_cli, "check", "--v2", "-r", bad,
                                        "-p", pkg, *report], 1)
    def stock_refusal(output):
        records = json.loads(output)
        unresolved = [
            d.get("error", {}).get("Resolver", {}).get("UnresolvedEntityAssociation")
            for d in records
        ]
        require(any(e and e["entity_type"] == "absent.entity" and
                    e["group_id"] == "metric.my.metric" for e in unresolved),
                f"{name}: stock did not report a typed resolver error")
        require(b"entity_association_unknown_entity" not in output, "reported obsolete policy finding")

    stock_refusal(diag)
    refusal_path = target / "refused-stock"
    stock_refusal(run("stock-negative-package", [stock, *base_cli, *pack, "-r", bad,
                                                "-o", refusal_path, *report], 1))
    require(not refusal_path.exists(), "stock package changed the absent destination")
    sentinels = {"manifest.yaml": b"keep manifest\n", "resolved.yaml": b"keep publication\n"}

    def prepare_and_check_no_clobber(destination, refuse):
        destination.mkdir()
        for filename, data in sentinels.items():
            (destination / filename).write_bytes(data)
        refuse()
        require({p.name: p.read_bytes() for p in destination.iterdir()} == sentinels,
                f"{name}: package clobbered the preexisting {destination.name} destination")

    prepare_and_check_no_clobber(refusal_path, lambda: stock_refusal(
        run("stock-negative-no-clobber", [stock, *base_cli, *pack, "-r", bad, "-o", refusal_path, *report], 1)
    ))
    if native:
        def native_refusal(output):
            records = json.loads(output)
            msgs = [d.get("error", {}).get("Config", {}).get("error", "") for d in records]
            require(any("unresolved entity association absent.entity" in msg and
                        "my.metric" in msg and ".all_of.1.one_of.0." in msg for msg in msgs),
                    f"{name}: native did not report the expected nested resolution failure")
            require(b"entity_association_unknown_entity" not in output, "reported obsolete policy finding")

        native_refusal(run("native-negative-check", [native, *base_cli, *check,
                                                    "--cue-file", "bad.cue", *native_report], 1))
        refused = target / "refused-native"
        pkg_args = [native, *base_cli, *pack, "--cue-file", "bad.cue",
                    "--cue-file", "publication.cue", "-o", refused, *native_report]
        native_refusal(run("native-negative-package", pkg_args, 1))
        require(not refused.exists(), "native package changed the absent destination")
        prepare_and_check_no_clobber(
            refused, lambda: native_refusal(run("native-negative-no-clobber", pkg_args, 1))
        )
    else:
        result = subprocess.run([cue, "vet", "-c", SOURCE / "registry.cue", "bad.cue"],
                                cwd=target, capture_output=True, timeout=60)
        require(result.returncode == 1 and b"unresolved entity association absent.entity" in result.stderr
                and b"my.metric" in result.stderr, "direct CUE did not decline the nested leaf")

    receipt = {"id": row["id"], "mapping": row["native_mapping"], "findings": 0,
               "enforcement": "typed_resolution", "legacy_string_policy_executed_natively": False,
               "status": "pass" if native else "projection_only",
               "stock_nonpolicy_diagnostics": len(stock_warnings), "exit": 0,
               "evidence": evidence_rows}
    return receipt


def executable(name, default):
    found = shutil.which(os.environ.get(name, default))
    require(found is not None, f"{name}: executable not found")
    return Path(found).resolve()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--projection-only", action="store_true")
    options = parser.parse_args()
    stock = executable("WEAVER", "weaver")
    cue = executable("CUE", "cue")
    native = None if options.projection_only else executable("WEAVER_CLI", "target/debug/weaver")
    store = Path(os.environ["WEAVER_PACKAGES"]).resolve()
    require(subprocess.check_output([stock, "--version"], text=True).strip() == "weaver 0.29.0",
            "expected stock Weaver v0.29.0")
    with tempfile.TemporaryDirectory(prefix="weaver-association-evidence-") as path:
        root = Path(path)
        corpus = root / "corpus"
        corpus.mkdir()
        archive = root / "pinned.tar"
        with archive.open("wb") as stream:
            subprocess.run(["git", "-C", str(store), "archive", PIN, PACKAGE,
                            "diagnostic_templates"], stdout=stream, check=True)
        with tarfile.open(archive) as bundle:
            bundle.extractall(corpus, filter="data")
        ledger = json.loads((SOURCE / "testdata/official-policy/ledger.json").read_bytes())
        rows = [r for r in ledger["cases"] if r["id"].startswith("entity_associations/")]
        require(len(rows) == len(CASES), "locked association IDs changed")
        for row in rows:
            fixture = corpus / PACKAGE / "tests" / row["id"].split("/")[-1]
            qualify_association(row, stock, native, cue, corpus, fixture, root / "evidence")
        print("Both locked association trees matched; nested unresolved leaves fail before publication"
              + (" (stock and native CLI)." if native else " (stock and direct CUE only)."))


if __name__ == "__main__":
    main()
