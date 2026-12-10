#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Qualify the pinned official stock policies without implying native coverage."""
import argparse
from collections import Counter
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile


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


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("packages", type=Path, help="local weaver-packages Git checkout")
    parser.add_argument("evidence", type=Path, help="fresh result directory (raw streams kept separately)")
    parser.add_argument("--stock", default=os.environ.get("WEAVER", "weaver"))
    parser.add_argument("--current-legacy", help="optional same-candidate legacy binary through the same cases")
    parser.add_argument("--require-native", action="store_true",
                        help="fail until every pinned case has an executed native mapping")
    options = parser.parse_args()
    ledger = json.loads((Path(__file__).parent / "testdata/official-policy/ledger.json").read_bytes())
    cases = ledger["cases"]
    case_ids = [row["id"] for row in cases]
    require(list(dict.fromkeys(case_ids)) == sorted(case_ids), "ledger IDs must be unique and sorted")
    require(len(case_ids) == 38 and Counter(s.split("/")[0] for s in case_ids) == ledger["count_by_family"],
            "official policy ledger must count exactly 38 known cases")
    require(Counter(row["stage"] for row in cases) == {"policy": 36, "model-rejection": 2}
            and Counter(row["status"] for row in cases) == {0: 5, 1: 33}
            and sum(row["findings"] for row in cases) == 98, "official policy outcomes changed")
    # No mechanism here can turn a historical, scoped, or unported row green.
    require(all(row["native_mapping"] in {"unported", "scoped_only"} for row in cases),
            "native coverage requires an actual native runner, not a ledger status override")

    stock = executable(options.stock)
    version = subprocess.check_output([stock, "--version"], text=True).strip()
    require(version == ledger["stock_version"], f"unexpected stock version: {version}")
    evidence = options.evidence.resolve()
    evidence.mkdir(parents=True)
    with tempfile.TemporaryDirectory(prefix="weaver-official-policy-") as tmp:
        corpus = Path(tmp)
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
        require(tree(corpus) == initial, "locked archive files changed or unexpected artifacts were written")
    native = [{"id": row["id"], "mapping": row["native_mapping"], "status": "not_run"} for row in cases]
    result = {
        "schema_version": 1, "corpus_commit": ledger["corpus_commit"], "archive_sha256": archive_hash,
        "case_count": len(case_ids), "lanes": matches, "native": native,
        "native_release_gate": "blocked",
    }
    (evidence / "result.json").write_text(json.dumps(result, indent=2) + "\n")
    print("Stock policy oracle: 38 cases, 36 policy outcomes, 2 model rejections, 98 findings.")
    print("Native gate BLOCKED: 0 of 38 cases executed natively; scoped slices are not full parity.")
    return 3 if options.require_native else 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (KeyError, OSError, ValueError, subprocess.SubprocessError, tarfile.TarError) as error:
        raise SystemExit(f"official policy qualification failed: {error}") from error
