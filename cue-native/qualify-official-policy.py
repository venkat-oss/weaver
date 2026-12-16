#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Qualify the pinned official stock policies without implying native coverage."""
import argparse
from collections import Counter
import hashlib
import json
import os
from pathlib import Path
from runpy import run_path
import shutil
import subprocess
import tarfile
import tempfile

# The qualification checkout must remain clean even with bytecode caching enabled.
qualify_association = run_path(str(Path(__file__).with_name("association_resolution_evidence.py")))[
    "qualify_association"
]

_enum_boundary = run_path(str(Path(__file__).with_name("enum_id_boundary_evidence.py")))
qualify_enum_boundary = _enum_boundary["qualify_enum_boundary"]
ENUM_BOUNDARY_CASE = _enum_boundary["CASE_ID"]
ENUM_AUTHORING_MAPPING = "native_authored_enum_id_diagnostics"


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def tree(root):
    return {
        path.relative_to(root).as_posix(): digest(path)
        for path in sorted(root.rglob("*"))
        if path.is_file()
    }


def executable(value):
    path = shutil.which(value)
    require(path is not None, f"executable not found: {value}")
    return Path(path).resolve()


def normalize_finding(row):
    """Only the official fixture's empty-context convention is normalized."""
    row = json.loads(json.dumps(row))
    violation = row["error"]["violation"]
    if violation.get("context") in (None, {}):
        violation.pop("context", None)
        row["diagnostic"]["message"] = row["diagnostic"]["message"].replace(", context={}", "")
    return json.dumps(row, sort_keys=True)


def normalize_policy_origin(row, expected_origin):
    """Compare findings while proving each lane reports its own policy origin."""
    row = json.loads(json.dumps(row))
    require(row["error"]["provenance"] == expected_origin,
            f"unexpected policy provenance: {row['error']['provenance']}")
    suffix = ", provenance: " + expected_origin
    message = row["diagnostic"]["message"]
    require(message.endswith(suffix), "policy diagnostic has inconsistent provenance")
    row["error"]["provenance"] = "<verified-policy-origin>"
    row["diagnostic"]["message"] = message.removesuffix(suffix) + ", provenance: <verified-policy-origin>"
    return normalize_finding(row)


def qualify(row, binary, corpus, fixture, evidence):
    case_id = row["id"]
    package = fixture.parent.parent
    expected_path = fixture / "expected-diagnostic-output.json"
    require(expected_path.is_file(), f"{case_id}: missing expected diagnostics")
    expected = json.loads(expected_path.read_bytes())
    require(isinstance(expected, list), f"{case_id}: invalid expected diagnostics")
    error_path = fixture / "expected_model_error"
    is_model_rejection = row["stage"] == "model-rejection"
    require(is_model_rejection == error_path.is_file(), f"{case_id}: model-gate drift")

    args = [
        str(binary), "registry", "check", "-r", "current", "--v2", "--quiet",
        "--diagnostic-template", str(corpus / "diagnostic_templates"),
        "--diagnostic-format", "json", "--diagnostic-stdout",
    ]
    if (fixture / "base").is_dir():
        args += ["--baseline-registry", "base"]
    if not is_model_rejection:
        args += ["-p", str(package)]
    # No target policies, binary, or expected files are obtained over the network.
    env = {**os.environ, "NO_COLOR": "1"}
    env.pop("UPDATE_EXPECTED", None)
    result = subprocess.run(args, cwd=fixture, env=env, capture_output=True, timeout=60)
    target = evidence / case_id
    target.mkdir(parents=True)
    for name, data in (("stdout", result.stdout), ("stderr", result.stderr)):
        (target / name).write_bytes(data)
    (target / "process.json").write_text(
        json.dumps({"argv": args, "cwd_relative": str(fixture.relative_to(corpus)),
                    "status": result.returncode}, indent=2) + "\n"
    )

    require(result.returncode == row["status"],
            f"{case_id}: exit {result.returncode}, expected {row['status']}")
    require(not result.stderr, f"{case_id}: unexpected stderr")
    actual = json.loads(result.stdout)
    require(isinstance(actual, list) and len(actual) == row["diagnostic_rows"],
            f"{case_id}: diagnostic count mismatch")
    findings = [d for d in actual if d.get("error", {}).get("violation", {}).get("type") == "PolicyFinding"]
    require(len(findings) == row["findings"], f"{case_id}: finding count mismatch")
    other = [d for d in actual if d not in findings]
    if is_model_rejection:
        text = " ".join(error_path.read_text().split())
        require(text and any(
            text in " ".join(d["diagnostic"]["message"].split())
            and "Resolver" in d.get("error", {})
            for d in other
        ), f"{case_id}: missing expected structured model rejection")
    else:
        require(all(d["diagnostic"].get("severity") == "Warning" for d in other),
                f"{case_id}: unexpected non-policy error")
        require(sorted(map(normalize_finding, findings)) == sorted(map(normalize_finding, expected)),
                f"{case_id}: stock finding payload drift")
    return {
        "id": case_id, "stage": row["stage"], "exit": result.returncode,
        "findings": len(findings), "diagnostic_rows": len(actual), "status": "pass",
        "stdout_sha256": digest(target / "stdout"), "stderr_sha256": digest(target / "stderr"),
    }



NATIVE_POLICIES = {
    "native_typed_rename_resolution": {
        "cases": {"stability/attribute_renamed_to_invalid", "stability/metric_renamed_to_invalid"},
        "rules": [],
        "baseline": False,
    },
    "native_typed_association_resolution": {
        "cases": {"entity_associations/nested_entity_association",
                  "entity_associations/valid_entity_association"},
        "rules": [],
        "baseline": False,
    },
    "native_signal_binding_stability_policy": {
        "cases": {
            "stability/attribute_group_experimental_attribute",
            "stability/entity_experimental_attribute",
            "stability/event_experimental_attribute",
            "stability/metric_experimental_attribute",
            "stability/metric_experimental_attribute_exception",
            "stability/metric_lower_stability_release_candidate",
            "stability/span_experimental_attribute",
        },
        "rules": ["signal_binding_stability"],
        "baseline": False,
    },
    "native_enum_member_stability_policy": {
        "cases": {
            "stability/enum_member_higher_stability",
        },
        "rules": ["enum_member_stability"],
        "baseline": False,
    },
    "native_entity_compatibility": {
        "cases": {"backwards-compatibility/entities", "backwards-compatibility/entity_refinement_exceptions"},
        "rules": ["entity_compatibility"],
    },
    "native_attribute_group_compatibility": {
        "cases": {"backwards-compatibility/attribute_groups"},
        "rules": ["attribute_group_compatibility"],
    },
    "native_attribute_compatibility_policy": {
        "cases": {"backwards-compatibility/attribute"},
        "rules": ["attribute_compatibility"],
    },
    "native_event_policy": {
        "cases": {"backwards-compatibility/events", "backwards-compatibility/event_refinement_exceptions"},
        "rules": ["event_binding_removals", "event_removals", "event_stability_changes"],
    },
    "native_metric_policy": {
        "cases": {"backwards-compatibility/metrics", "backwards-compatibility/metric_refinement_exceptions"},
        "rules": ["metric_binding_additions", "metric_removals", "metric_shape_changes", "metric_stability_changes"],
    },
    "native_signal_constant_policy": {
        "cases": {"naming_conventions/metric_constant_collision", "naming_conventions/span_constant_collision"},
        "rules": ["signal_constant_collisions"],
        "baseline": False,
    },
    "native_attribute_constant_policy": {
        "cases": {"naming_conventions/attribute_constant_collision"},
        "rules": ["attribute_constant_collisions"],
        "baseline": False,
    },
    "native_enum_member_collision_policy": {
        "cases": {"naming_conventions/enum_member_constant_collision", "naming_conventions/enum_member_value_collision"},
        "rules": ["enum_member_collisions"],
        "baseline": False,
    },
    "native_all_naming_policy": {
        "cases": {"naming_conventions/all_valid"},
        # Execute the whole supported naming suite, not a vacuous empty-policy
        # pass. Duplicate member IDs are also gated by the typed importer.
        "rules": ["name_format", "metric_brief_period", "metric_namespace_collisions",
                  "attribute_namespace_collisions", "signal_constant_collisions",
                  "attribute_constant_collisions", "enum_member_collisions",
                  "complex_attribute_usage", "unbounded_attributes", "reference_attributes"],
        "baseline": False,
    },
    "native_reference_attribute_policy": {
        "cases": {"naming_conventions/reference_attribute_violations"},
        "rules": ["reference_attributes"],
        "baseline": False,
    },
    "native_unbounded_attribute_policy": {
        "cases": {"naming_conventions/unbounded_attribute_required"},
        "rules": ["unbounded_attributes"],
        "baseline": False,
    },
    "native_name_format_policy": {
        "cases": {"naming_conventions/names_violations"},
        "rules": ["name_format", "metric_brief_period"],
        "baseline": False,
    },
    "native_complex_attribute_policy": {
        "cases": {"naming_conventions/attribute_complex_type_violation"},
        "rules": ["complex_attribute_usage"],
        "baseline": False,
    },
    "native_deprecation_rename_policy": {
        "cases": {"stability/attribute_renamed_to_type_mismatch", "stability/attribute_renamed_to_valid", "stability/enum_member_renamed_to_invalid"},
        "rules": ["deprecation_renames"],
        "baseline": False,
    },
    "native_metric_brief_period_policy": {
        "cases": {"naming_conventions/metric_brief_period"},
        "rules": ["metric_brief_period"],
        "baseline": False,
    },
    "native_metric_namespace_policy": {
        "cases": {"naming_conventions/metric_namespace_collision"},
        "rules": ["metric_namespace_collisions"],
        "baseline": False,
    },
    "native_span_policy": {
        "cases": {"backwards-compatibility/spans"},
        "rules": ["span_retained_compatibility", "span_removals"],
    },
    "native_span_removal_policy": {
        "cases": {"backwards-compatibility/span_refinement_exceptions"},
        "rules": ["span_removals"],
    },
}
NATIVE_MAPPINGS = {case: name for name, group in NATIVE_POLICIES.items() for case in group["cases"]}
NATIVE_MAPPINGS[ENUM_BOUNDARY_CASE] = ENUM_AUTHORING_MAPPING


def qualify_authored_enum(row, binary, cue, corpus, fixture, evidence):
    """Compare findings on untouched source, without requesting a canonical artifact."""
    require(row["id"] == ENUM_BOUNDARY_CASE and row["stage"] == "policy"
            and row["status"] == 1 and row["findings"] == 2,
            "locked authored enum outcome changed")
    target = evidence / row["id"]
    tools = target / "bin"
    tools.mkdir(parents=True)
    (tools / "cue").symlink_to(cue)
    model = fixture / "current/model.yaml"
    input_digest = digest(model)
    (target / "weaver.toml").write_text("# Deliberately empty; no host configuration.\n")
    argv = list(map(str, [binary, "--quiet", "--config", "weaver.toml", "registry",
                         "check", "--v2", "--cue-authoring-enum-file", model,
                         "--diagnostic-format", "json", "--diagnostic-stdout",
                         "--diagnostic-template", corpus / "diagnostic_templates"]))
    env = {key: val for key, val in os.environ.items()
           if not key.startswith("WEAVER_") and key != "UPDATE_EXPECTED"}
    env.update(NO_COLOR="1", PATH=str(tools) + os.pathsep + os.environ.get("PATH", os.defpath))
    result = subprocess.run(argv, cwd=target, env=env, capture_output=True, timeout=60)
    for name in ("stdout", "stderr"):
        (target / f"check.{name}").write_bytes(getattr(result, name))
    (target / "process.json").write_text(json.dumps({
        "argv": argv, "status": result.returncode, "input_sha256": input_digest,
    }, indent=2) + "\n")
    require(result.returncode == 1 and not result.stderr, "authored enum check outcome changed")
    actual = json.loads(result.stdout)
    expected = json.loads((fixture / "expected-diagnostic-output.json").read_bytes())
    require(isinstance(actual, list) and len(actual) == len(expected) == 2,
            "authored enum must return exactly two findings without extra diagnostics")
    require(sorted(normalize_policy_origin(r, "cue-authored-enum") for r in actual)
            == sorted(normalize_policy_origin(r, "current") for r in expected),
            "authored enum finding payload drift")
    require(digest(model) == input_digest, "authored enum source was changed")
    require({p.name for p in target.iterdir()} ==
            {"bin", "weaver.toml", "check.stdout", "check.stderr", "process.json"},
            "authored enum check created an unexpected artifact")
    return {"id": row["id"], "mapping": ENUM_AUTHORING_MAPPING, "status": "pass",
            "enforcement": "authored_cue_diagnostic", "exit": result.returncode,
            "findings": len(actual), "locked_input_sha256": input_digest,
            "stdout_sha256": digest(target / "check.stdout"),
            "stderr_sha256": digest(target / "check.stderr")}


def qualify_native(row, binary, cue, source, corpus, fixture, evidence):
    """Apply the reviewed CUE policy rules to the unmodified V2 fixture."""
    case_id = row["id"]
    target = evidence / case_id
    target.mkdir(parents=True)
    expected = json.loads((fixture / "expected-diagnostic-output.json").read_bytes())
    commands = []
    # Weaver spawns "cue" from PATH, even when this runner is given a custom CUE path.
    tools = target / "bin"
    tools.mkdir()
    (tools / "cue").symlink_to(cue)
    env = {**os.environ, "NO_COLOR": "1",
           "PATH": str(tools) + os.pathsep + os.environ.get("PATH", os.defpath)}
    env.pop("UPDATE_EXPECTED", None)

    def run(args, label, status=0, stderr=False):
        argv = list(map(str, args))
        result = subprocess.run(argv, cwd=target, env=env, capture_output=True, timeout=60)
        commands.append({"argv": argv, "status": result.returncode})
        (target / (label + ".stdout")).write_bytes(result.stdout)
        (target / (label + ".stderr")).write_bytes(result.stderr)
        (target / "process.json").write_text(json.dumps(commands, indent=2) + "\n")
        require(result.returncode == status,
                f"{case_id}: {label} exit {result.returncode}, expected {status}")
        if stderr:
            require(not result.stdout and result.stderr, f"{case_id}: {label} expected stderr only")
            return result.stderr
        require(not result.stderr, f"{case_id}: {label} unexpected stderr")
        return result.stdout

    mapping = NATIVE_POLICIES[row["native_mapping"]]
    needs_baseline = mapping.get("baseline", True)
    require(needs_baseline == (fixture / "base").is_dir(), f"{case_id}: mapped baseline scope drift")
    for side in (("base", "current") if needs_baseline else ("current",)):
        models = sorted((fixture / side).iterdir())
        require([f.name for f in models] == ["model.yaml"],
                f"{case_id}: {side} mapping requires exactly one authored model")
        encoded = run([cue, "export", source / "registry.cue", source / "import-v2.cue",
                       models[0], "-l", "source:", "-e", "registry"], side + "-import")
        imported = target / (side + ".json")
        imported.write_bytes(encoded)
        run([cue, "import", "-p", "registry", "-l", "registry:", imported,
             "-o", side + ".cue"], side + "-format")
        if row["stage"] != "model-rejection":
            run([cue, "vet", "-c", source / "registry.cue", side + ".cue"], side + "-validate")

    if row["native_mapping"] == "native_typed_rename_resolution":
        require(row["stage"] == "model-rejection" and row["status"] == 1 and row["findings"] == 0,
                f"{case_id}: locked model-rejection outcome changed")
        expected_message = " ".join((fixture / "expected_model_error").read_text().split())
        require(expected_message.endswith(".") and expected_message.count("`") == 6,
                f"{case_id}: locked semantic rejection wording changed")
        # Stock uses Markdown code spans and a full stop. CUE prints the
        # resolver field and appends a colon before its source location.
        cue_message = "resolvedRegistry: " + expected_message.replace("`", "").removesuffix(".") + ":"
        output = run([cue, "vet", "-c", source / "registry.cue", "current.cue"],
                     "typed-resolver", 1, stderr=True)
        require(cue_message in output.decode().splitlines(),
                f"{case_id}: CUE did not reject the locked missing target")
        if binary:
            (target / "weaver.toml").write_text("# Deliberately empty; no host configuration.\n")
            (target / "publication.cue").write_text(
                'package registry\npublication: {schema_url: "https://example.test/schemas/1.0.0", stability: "stable"}\n'
            )
            cli = [binary, "--quiet", "--config", "weaver.toml", "registry"]
            args = ["--v2", "--skip-policies", "--cue-file", "current.cue",
                    "--diagnostic-format", "json", "--diagnostic-stdout"]

            def refusal(output):
                records = json.loads(output)
                require(isinstance(records, list) and len(records) == 1,
                        f"{case_id}: expected one model diagnostic")
                error = records[0]["error"]
                first_line = error.get("Config", {}).get("error", "").partition("\n")[0]
                require(first_line == "CUE registry: cue vet failed (exit status: 1): " + cue_message
                        and not error.get("violation"),
                        f"{case_id}: expected CUE model refusal, not a policy finding")

            refusal(run([*cli, "check", *args], "check", 1))
            dest = target / "refused-package"
            package = [*cli, "package", *args, "--cue-file", "publication.cue",
                       "--resolved-registry-uri", "resolved.yaml", "-o", dest]
            refusal(run(package, "package", 1))
            require(not dest.exists(), f"{case_id}: package created artifacts despite model rejection")
            dest.mkdir()
            sentinels = {"manifest.yaml": b"keep manifest\n", "resolved.yaml": b"keep publication\n"}
            for name, data in sentinels.items():
                (dest / name).write_bytes(data)
            refusal(run(package, "package-no-clobber", 1))
            require({p.name: p.read_bytes() for p in dest.iterdir()} == sentinels,
                    f"{case_id}: rejection modified a pre-existing package")

        return {"id": case_id, "mapping": row["native_mapping"], "exit": 1, "findings": 0,
                "enforcement": "typed_resolution", "status": "pass" if binary else "projection_only",
                "resolver_stderr_sha256": digest(target / "typed-resolver.stderr"),
                "check_stdout_sha256": digest(target / "check.stdout") if binary else None}

    rules = mapping["rules"]
    (target / "policy.cue").write_text("package registry\npackagePolicy: {\n" +
                                     "".join(f"    {rule}: true\n" for rule in rules) + "}\n")
    (target / "weaver.toml").write_text("# Deliberately empty; no host configuration.\n")
    check_args = [
        binary, "--quiet", "--config", "weaver.toml", "registry", "check", "--v2",
        "--cue-file", "current.cue",
        "--cue-policy-file", "policy.cue", "--diagnostic-format", "json", "--diagnostic-stdout",
        "--diagnostic-template", corpus / "diagnostic_templates",
    ]
    if needs_baseline:
        check_args += ["--cue-baseline-file", "base.cue"]
    if binary:
        output = run(check_args, "check", row["status"])
        if row["findings"] == 0:
            require(expected == [] and output == b"",
                    f"{case_id}: expected a finding-free check with empty stdout")
            actual = []
        else:
            actual = json.loads(output)
        require(isinstance(actual, list) and len(actual) == row["findings"],
                f"{case_id}: native diagnostics do not match the policy finding count")
        require(sorted(normalize_policy_origin(row, "policy.cue") for row in actual)
                == sorted(normalize_policy_origin(row, "current") for row in expected),
                f"{case_id}: native finding payload drift")
        return {
            "id": case_id, "mapping": row["native_mapping"], "status": "pass",
            "exit": row["status"], "findings": len(actual),
            "stdout_sha256": digest(target / "check.stdout"),
            "stderr_sha256": digest(target / "check.stderr"),
        }

    facts_args = []
    if needs_baseline:
        facts = run([cue, "export", source / "registry.cue", source / "policy-baseline.cue",
                     "base.cue", "-e", "policyBaselineFacts"], "baseline-projection")
        (target / "facts.cue").write_bytes(b"package registry\n_policyBaselineFacts: close(" +
                                            facts.strip() + b")\n")
        facts_args.append("facts.cue")
    projection = json.loads(run([
        cue, "export", source / "registry.cue", source / "materialized.cue", source / "package-policy.cue",
        "current.cue", "policy.cue", *facts_args, "-e", "packageFindings",
    ], "policy-projection"))
    # The direct projection produces raw policy findings, not diagnostic wrappers.
    def raw(row):
        finding = dict(row)
        finding.pop("type", None)
        # The CLI materializes absent optional signal fields as JSON null.
        for key in ("signal_name", "signal_type"):
            if finding.get(key) is None:
                finding.pop(key, None)
        if finding.get("context") in (None, {}):
            finding.pop("context", None)
        return json.dumps(finding, sort_keys=True)
    require(sorted(map(raw, projection)) == sorted(raw(row["error"]["violation"]) for row in expected),
            f"{case_id}: CUE projection finding payload drift: {projection}")
    return {"id": case_id, "mapping": row["native_mapping"], "status": "projection_only",
            "findings": len(projection),
            "stdout_sha256": digest(target / "policy-projection.stdout"),
            "stderr_sha256": digest(target / "policy-projection.stderr")}



def extract_declared_archive(archive, corpus, revision):
    checksum = digest(archive)
    require(checksum == "7aa164e63a8386ce6b3d8a2a0b27f8cdf55a44f1913eb7604c82b0fec1b08344", "unexpected official packages archive digest")
    prefix = "opentelemetry-weaver-packages-" + revision + "/"
    trees = ("policies/check", "diagnostic_templates")
    with tarfile.open(archive) as bundle:
        selected = []
        for member in bundle.getmembers():
            if not member.name.startswith(prefix):
                continue
            path = member.name.removeprefix(prefix)
            if any(path == tree or path.startswith(tree + "/") for tree in trees):
                member.name = path
                selected.append(member)
        require(bool(selected), "official archive has no declared policy trees")
        bundle.extractall(corpus, members=selected, filter="data")
    return checksum


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("packages", type=Path, nargs="?", help="local weaver-packages Git checkout")
    parser.add_argument("--packages-archive", type=Path, help="SHA-256 pinned Bazel fixture archive")
    parser.add_argument("evidence", type=Path, help="fresh result directory (raw streams kept separately)")
    parser.add_argument("--stock", default=os.environ.get("WEAVER", "weaver"))
    parser.add_argument("--current-legacy", help="optional same-candidate legacy binary through the same cases")
    runner = parser.add_mutually_exclusive_group()
    runner.add_argument("--native", help="optional candidate CLI built with the same embedded CUE source")
    runner.add_argument("--projection-only", action="store_true",
                        help="compare direct CUE findings without counting any native CLI passes")
    parser.add_argument("--cue", default=os.environ.get("CUE", "cue"))
    parser.add_argument("--require-native", action="store_true",
                        help="fail until every pinned case has an executed native mapping")
    parser.add_argument("--require-enum-boundary-evidence", action="store_true",
                        help="record the structural enum ID refusal separately; requires native and legacy binaries")
    options = parser.parse_intermixed_args()
    if bool(options.packages) == bool(options.packages_archive):
        parser.error("supply either a local packages checkout or --packages-archive")
    if options.require_enum_boundary_evidence and not (options.native and options.current_legacy):
        parser.error("--require-enum-boundary-evidence requires --native and --current-legacy")
    ledger = json.loads((Path(__file__).parent / "testdata/official-policy/ledger.json").read_bytes())
    cases = ledger["cases"]
    case_ids = [row["id"] for row in cases]
    require(list(dict.fromkeys(case_ids)) == sorted(case_ids), "ledger IDs must be unique and sorted")
    require(len(case_ids) == 38 and Counter(s.split("/")[0] for s in case_ids) == ledger["count_by_family"],
            "official policy ledger must count exactly 38 known cases")
    require(Counter(row["stage"] for row in cases) == {"policy": 36, "model-rejection": 2}
            and Counter(row["status"] for row in cases) == {0: 5, 1: 33}
            and sum(row["findings"] for row in cases) == 98, "official policy outcomes changed")
    exact_mappings = {*NATIVE_POLICIES, ENUM_AUTHORING_MAPPING}
    require(all(row["native_mapping"] in {"unported", "scoped_only", *exact_mappings}
                for row in cases), "unknown native fixture mapping")
    require({r["id"]: r["native_mapping"] for r in cases if r["native_mapping"] in exact_mappings}
            == NATIVE_MAPPINGS, "native fixture mappings must be complete and exact")

    stock = executable(options.stock)
    version = subprocess.check_output([stock, "--version"], text=True).strip()
    require(version == ledger["stock_version"], f"unexpected stock version: {version}")
    native_binary = executable(options.native) if options.native else None
    native_cue = executable(options.cue) if native_binary or options.projection_only else None
    native_hash = digest(native_binary) if native_binary else None
    cue_hash = digest(native_cue) if native_cue else None
    source = Path(__file__).resolve().parent
    proof_source_hashes = {
        name: digest(source / name)
        for name in ("registry.cue", "import-v2.cue", "materialized.cue", "package-policy.cue",
                     "policy-baseline.cue", "association_resolution_evidence.py",
                     "enum_id_boundary_evidence.py", "authored-enum-policy.cue")
    }
    evidence = options.evidence.resolve()
    evidence.mkdir(parents=True)
    with tempfile.TemporaryDirectory(prefix="weaver-official-policy-") as tmp:
        corpus = Path(tmp)
        if options.packages_archive:
            archive_hash = extract_declared_archive(options.packages_archive, corpus, ledger["corpus_commit"])
        else:
            archive = corpus / "pinned.tar"
            with archive.open("wb") as stream:
                subprocess.run(
                    ["git", "-C", str(options.packages.resolve()), "archive", ledger["corpus_commit"],
                     "policies/check", "diagnostic_templates"], stdout=stream, check=True
                )
            archive_hash = digest(archive)
            with tarfile.open(archive) as bundle:
                bundle.extractall(corpus, filter="data")
        initial = tree(corpus)
        discovered = {
            f"{fixture.parent.parent.name}/{fixture.name}": fixture
            for fixture in (corpus / "policies/check").glob("*/tests/*") if fixture.is_dir()
        }
        require(set(discovered) == set(case_ids),
                f"unknown fixtures: {sorted(set(discovered) - set(case_ids))}; "
                f"missing fixtures: {sorted(set(case_ids) - set(discovered))}")
        matches = {}
        binaries = {"stock": stock}
        if options.current_legacy:
            binaries["current_legacy"] = executable(options.current_legacy)
        for lane, binary in binaries.items():
            binary_hash = digest(binary)
            matches[lane] = {
                "binary_sha256": binary_hash,
                "cases": [qualify(row, binary, corpus, discovered[row["id"]], evidence / lane) for row in cases],
            }
            require(digest(binary) == binary_hash, f"{lane} binary changed during qualification")
        if "current_legacy" in matches:
            require(matches["stock"]["cases"] == matches["current_legacy"]["cases"],
                    "same-candidate legacy differs from stock; explicit reviewed normalization needed")
        native = [
            qualify_association(row, stock, native_binary, native_cue, corpus,
                                discovered[row["id"]], evidence / "native")
            if native_cue and row["native_mapping"] == "native_typed_association_resolution"
            else qualify_authored_enum(row, native_binary, native_cue, corpus,
                                       discovered[row["id"]], evidence / "native")
            if native_binary and row["native_mapping"] == ENUM_AUTHORING_MAPPING
            else qualify_native(row, native_binary, native_cue, source, corpus,
                                discovered[row["id"]], evidence / "native")
            if native_cue and row["native_mapping"] in NATIVE_POLICIES
            else {"id": row["id"], "mapping": row["native_mapping"], "status": "not_run"}
            for row in cases
        ]
        boundary = None
        if options.require_enum_boundary_evidence:
            stock_case, = [r for r in matches["stock"]["cases"] if r["id"] == ENUM_BOUNDARY_CASE]
            legacy_case, = [r for r in matches["current_legacy"]["cases"] if r["id"] == ENUM_BOUNDARY_CASE]
            native_case, = [r for r in native if r["id"] == ENUM_BOUNDARY_CASE]
            require(stock_case["stage"] == "policy" and stock_case["exit"] == 1
                    and stock_case["findings"] == 2 and stock_case == legacy_case
                    and native_case["status"] == "pass"
                    and native_case["enforcement"] == "authored_cue_diagnostic",
                    "require both verified authored findings and independent enum boundary proof")
            boundary = qualify_enum_boundary(
                native_cue, native_binary, source, discovered[ENUM_BOUNDARY_CASE],
                evidence / "enum-id-boundary", stock_case, legacy_case,
            )
            require(boundary["locked_input_sha256"] == native_case["locked_input_sha256"],
                    "strict refusal and authored check must use the same pinned input")
        if native_cue:
            require((not native_binary or digest(native_binary) == native_hash) and digest(native_cue) == cue_hash,
                    "native binary or CUE executable changed during qualification")
            require(all(digest(source / name) == checksum for name, checksum in proof_source_hashes.items()),
                    "native CUE proof source changed during qualification")
        require(tree(corpus) == initial, "locked archive files changed or unexpected artifacts were written")
    passed = sum(row["status"] == "pass" for row in native)
    gate = ("passed" if passed == len(cases) and boundary
            and matches["current_legacy"]["binary_sha256"] == native_hash else "blocked")
    result = {
        "schema_version": 1, "corpus_commit": ledger["corpus_commit"], "archive_sha256": archive_hash,
        "case_count": len(case_ids), "lanes": matches, "native": native,
        "native_evidence": {
            "binary_sha256": native_hash, "cue_sha256": cue_hash,
            "source_sha256": proof_source_hashes,
        } if native_cue else None,
        "native_release_gate": gate,
    }
    if options.packages_archive:
        result["archive_kind"] = "pinned-github-source-archive"
    if boundary:
        result["enum_id_boundary"] = boundary
    (evidence / "result.json").write_text(json.dumps(result, indent=2) + "\n")
    print("Stock policy oracle: 38 cases, 36 policy outcomes, 2 model rejections, 98 findings.")
    if options.projection_only:
        print(f"CUE projection only: {sum(row['status'] == 'projection_only' for row in native)} mapped cases.")
    print(f"Official native policy gate {gate.upper()}: {passed} of 38 case outcomes; "
          "this gate does not attest to general compatibility or engine retirement.")
    return 3 if options.require_native and gate != "passed" else 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (KeyError, OSError, ValueError, subprocess.SubprocessError, tarfile.TarError) as error:
        raise SystemExit(f"official policy qualification failed: {error}") from error
