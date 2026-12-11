#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Run a bounded workflow matrix that distinguishes optional profiles from engine retirement."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parent.parent
PROFILES = ("stock", "default", "no-jq", "no-jinja-no-jq", "engine-free")
COMPAT = "legacy-compat"
BLOCKERS = {
    "minijinja": "Arbitrary authored Jinja templates and custom diagnostic formats; built-ins do not substitute.",
    "jaq": "Arbitrary template filters, conditions, modules, server queries and live/MCP preprocessing.",
    "regorus": "Arbitrary external registry and advice Rego policies, including live and MCP runtime advice.",
}
URL = "https://example.test/engine-disposition/1.0.0"
DENIAL = "engine_disposition_custom_denial"
DENIAL_MESSAGE = "The explicitly authored policy denied this package."
OTHER_URL = "https://example.test/engine-disposition/1.0.1"
SENTINEL = b"do not replace\n"


def digest(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def file_digest(path: Path) -> str:
    with path.open("rb") as data:
        return hashlib.file_digest(data, "sha256").hexdigest()


def binary(value: str) -> Path:
    executable = shutil.which(value)
    if not executable:
        raise argparse.ArgumentTypeError(f"executable not found: {value}")
    return Path(executable).resolve(strict=True)


def diagnostics(result: subprocess.CompletedProcess) -> list:
    try:
        rows = json.loads(result.stderr)
    except ValueError as error:
        raise RuntimeError(f"not JSON diagnostics: {result.stderr!r}") from error
    if not isinstance(rows, list) or not rows:
        raise RuntimeError(f"no diagnostic objects: {rows}")
    return rows


def require(ok: bool, why: object) -> None:
    if not ok:
        raise RuntimeError(str(why))


def refusal(result: subprocess.CompletedProcess, marker: str) -> None:
    require(result.returncode == 1 and not result.stdout, result)
    rows = diagnostics(result)
    require(any(marker in row["diagnostic"]["message"] for row in rows), rows)


def finding(result: subprocess.CompletedProcess, finding_id: str) -> None:
    require(result.returncode == 1 and not result.stdout, result)
    rows = diagnostics(result)
    require(any(row["error"].get("violation", {}).get("id") == finding_id for row in rows), rows)


def matrix(binaries: dict[str, Path], work: Path) -> dict:
    hashes = {p: file_digest(path) for p, path in binaries.items()}
    profiles = [p for p in hashes if p != COMPAT]
    require(len({hashes[p] for p in profiles}) == len(profiles),
            "stock and existing profile executables must have distinct bytes")
    if COMPAT in hashes:
        require(all(hashes[COMPAT] != hashes[p] for p in profiles if p != "default"),
                "compatibility binary may match default, but not a restricted or stock binary")
        require(not binaries[COMPAT].samefile(binaries["default"]),
                "provide the separately built compatibility artifact, not the default file")
    # Stock treats generate's command-level --config as template config.
    # Isolate the project through discovery instead, for both oracle and fork.
    config = work / ".weaver.toml"
    config.touch()
    source = work / "model"
    source.mkdir()
    source.joinpath("manifest.yaml").write_text(f"""file_format: definition_manifest/2.0
schema_url: {URL}
stability: stable
""")
    source.joinpath("definition.yaml").write_text("""file_format: definition/2
metrics:
  - name: app.mode
    brief: Application mode.
    requirement_level: opt_in
    stability: stable
    instrument: gauge
    unit: "1"
""")
    guarded = work / "guarded"
    shutil.copytree(source, guarded)
    guarded.joinpath("custom.rego").write_text(
        'package after_resolution\nimport rego.v1\n'
        f'deny contains {{"id": "{DENIAL}", "level": "violation", '
        f'"message": "{DENIAL_MESSAGE}"}}\n'
    )
    templates = work / "templates"
    for target, expression in (("identity", "."), ("select", ".schema_url")):
        parent = templates / "registry" / target
        parent.mkdir(parents=True)
        body = "ctx.schema_url" if target == "identity" else "ctx"
        parent.joinpath("mode.txt").write_text("mode={{ " + body + " }}\n")
        parent.joinpath("weaver.yaml").write_text(
            f"templates:\n  - template: mode.txt\n    filter: {expression}\n    application_mode: single\n"
        )
    home = work / "home"
    home.mkdir()
    env = {k: v for k, v in os.environ.items() if not k.startswith("WEAVER_")}
    env.update(HOME=str(home), XDG_CACHE_HOME=str(home/".cache"), TERM="dumb", NO_COLOR="1")
    fixture = ROOT / "cue-native/testdata/package-policy"
    inputs = [config, *sorted(source.iterdir()), guarded / "custom.rego",
              *sorted(p for p in templates.rglob("*") if p.is_file())]
    cues = [fixture / f"{name}.cue" for name in ("registry", "policy", "violations")]
    # These explicitly authored CUE inputs mirror only the stock fixture's
    # one schema owner. They are not based on parsing the Rego source code.
    if len(binaries) > 1:
        owner_models = [work / "owner.cue", work / "other-owner.cue"]
        for owner_url, model in zip((URL, OTHER_URL), owner_models, strict=True):
            model.write_text(f"""package registry
registry: metrics: "app.mode": {{
    brief: "Application mode."
    requirement_level: "opt_in"
    stability: "stable"
    instrument: "gauge"
    unit: "1"
}}
publication: {{schema_url: "{owner_url}", stability: "stable"}}
""")
        owner_policy = work / "owner-policy.cue"
        owner_policy.write_text(f"""package registry
packagePolicy: rules: "{DENIAL}": {{
    select: {{kind: "schema_publication", schema_url: "{URL}"}}
    diagnostic: {{level: "violation", message: "{DENIAL_MESSAGE}"}}
}}
""")
        inputs.extend([*owner_models, owner_policy])
    input_hashes = {str(path.relative_to(work)): file_digest(path) for path in inputs}
    if len(binaries) > 1:
        input_hashes.update({str(path.relative_to(ROOT)): file_digest(path) for path in cues})
    rows = {}

    def invoke(profile, command, *args):
        return subprocess.run(
            [binaries[profile], "--quiet", "registry", command,
             "--diagnostic-format", "json", *args],
            cwd=work, env=env, capture_output=True, timeout=60,
        )

    def record(workflow, profile, disposition, result, artifacts):
        rows.setdefault(workflow, {})[profile] = {
            "observed": disposition,
            "exit": result.returncode,
            "stdoutBytes": len(result.stdout),
            "stdoutSha256": digest(result.stdout),
            "stderrBytes": len(result.stderr),
            "stderrSha256": digest(result.stderr),
            "artifacts": {k: digest(data) for k, data in artifacts.items()},
        }

    def authored_denial(result):
        finding(result, DENIAL)
        rows = [row["error"]["violation"] for row in diagnostics(result) if "violation" in row["error"]]
        require(len(rows) == 1 and rows[0]["id"] == DENIAL, rows)
        return rows[0]

    artifact = b"mode=" + URL.encode()
    for profile in binaries:
        for target in ("identity", "select"):
            dest = work / f"{profile}-{target}"
            result = invoke(profile, "generate", "--v2", "--skip-policies", "-r", source,
                            "-t", "templates", target, dest.name)
            supported = profile in ("stock", "default", COMPAT) or (profile == "no-jq" and target == "identity")
            if supported:
                require(result.returncode == 0 and not result.stdout, result)
                require(dest.is_dir(), (result, list(work.iterdir())))
                outputs = {p.name: p.read_bytes() for p in dest.iterdir()}
                require(outputs == {"mode.txt": artifact}, outputs)
                record(target + "-template", profile, "retained-legacy", result, outputs)
            else:
                cause = "without legacy-jq support" if profile == "no-jq" else "Jinja templates are unavailable"
                refusal(result, cause)
                require(not dest.exists(), dest)
                record(target + "-template", profile, "pre-artifact-refusal", result, {})

        destination = work / f"{profile}-package"
        destination.mkdir()
        resolution = destination / "resolved.yaml"
        resolution.write_bytes(SENTINEL)
        before = resolution.stat()
        result = invoke(profile, "package", "--v2", "-r", guarded,
                        "--resolved-registry-uri", "resolved.yaml", "-o", destination)
        if profile == "engine-free":
            require(result.returncode == 1 and not result.stdout, result)
            errors = diagnostics(result)
            require(any(row["error"].get("Checker", {}).get("type") == "rego_unavailable"
                        for row in errors), errors)
            mode = "pre-artifact-refusal"
        else:
            finding(result, DENIAL)
            mode = "retained-policy-denial"
        outputs = {p.name: p.read_bytes() for p in destination.iterdir()}
        require(outputs == {"resolved.yaml": SENTINEL}, outputs)
        after = resolution.stat()
        require((before.st_ino, before.st_mtime_ns) == (after.st_ino, after.st_mtime_ns),
                f"{profile}: pre-existing package output was touched")
        record("custom-rego-package", profile, mode, result, outputs)
        if profile == "stock":
            stock_denial = authored_denial(result)

    # Compare actual scoped alternatives separately; never call these replacements
    # for the arbitrary legacy inputs exercised above.
    if len(binaries) > 1:
        cue_source = ("--v2", "--cue-file", fixture / "registry.cue")
        snapshots = []
        allowed_packages = []
        for profile in (p for p in binaries if p != "stock"):
            owner_args = ("--v2", "--resolved-registry-uri", "resolved.yaml",
                          "--cue-policy-file", owner_policy)
            for state in ("occupied", "absent"):
                parent = work / f"{profile}-cue-owner-{state}"
                output = parent / "package"
                sentinels = {}
                before = {}
                if state == "occupied":
                    output.mkdir(parents=True)
                    sentinels = {"manifest.yaml": SENTINEL, "resolved.yaml": SENTINEL}
                    for filename, data in sentinels.items():
                        sentinel = output / filename
                        sentinel.write_bytes(data)
                        stat = sentinel.stat()
                        before[filename] = (stat.st_ino, stat.st_mtime_ns)
                denied = invoke(profile, "package", *owner_args, "--cue-file", owner_models[0],
                                "-o", output)
                require(authored_denial(denied) == stock_denial, diagnostics(denied))
                if state == "occupied":
                    outputs = {p.name: p.read_bytes() for p in output.iterdir()}
                    require(outputs == sentinels, outputs)
                    for filename, identity in before.items():
                        stat = (output / filename).stat()
                        require((stat.st_ino, stat.st_mtime_ns) == identity,
                                f"{profile}: CUE pre-existing package output was touched")
                else:
                    require(not parent.exists(), f"{profile}: denied CUE package created a parent")
                    outputs = {}
                record("cue-exact-schema-freeze-" + state, profile, "scoped-native-policy-denial",
                       denied, outputs)

            output = work / f"{profile}-cue-other-owner"
            allowed = invoke(profile, "package", *owner_args, "--cue-file", owner_models[1], "-o", output)
            require(allowed.returncode == 0 and not allowed.stdout and not allowed.stderr, allowed)
            outputs = {p.name: p.read_bytes() for p in output.iterdir()}
            require(set(outputs) == {"manifest.yaml", "resolved.yaml"}, outputs)
            require(all(OTHER_URL.encode() in payload for payload in outputs.values()), outputs)
            allowed_packages.append(outputs)
            record("cue-exact-schema-freeze-nonmatch", profile, "scoped-native-owner-not-denied",
                   allowed, outputs)

            result = invoke(profile, "stats", *cue_source, "--format", "json")
            require(result.returncode == 0 and not result.stderr, result)
            stats = json.loads(result.stdout)
            require(stats["registry"]["metrics"]["common"]["count"] > 0, stats)
            snapshots.append(result.stdout)
            record("cue-structured-stats", profile, "scoped-native", result, {})
            result = invoke(profile, "check", *cue_source, "--cue-policy-file", fixture / "policy.cue",
                            "--cue-file", fixture / "violations.cue")
            finding(result, "forbidden_required_metric_attribute")
            record("cue-package-policy", profile, "scoped-native-policy-denial", result, {})
        require(len(set(snapshots)) == 1, "scoped structured stats differ by profile")
        require(all(package == allowed_packages[0] for package in allowed_packages),
                "allowed CUE exact-schema packages differ by profile")

    for label, path in binaries.items():
        require(file_digest(path) == hashes[label], f"{label} executable changed")
    require(all(file_digest(path) == input_hashes[str(path.relative_to(work))]
                for path in inputs), "an authored fixture changed during evaluation")
    if len(binaries) > 1:
        require(all(file_digest(path) == input_hashes[str(path.relative_to(ROOT))]
                    for path in cues), "a CUE fixture changed during evaluation")
    return {"profileBinariesSha256": hashes, "fixtureSha256": input_hashes, "workflowResults": rows}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--stock", type=binary, required=True)
    for profile in PROFILES[1:]:
        parser.add_argument("--" + profile, type=binary)
    parser.add_argument("--legacy-compat", type=binary,
                        help="separately built crypto-ring,legacy-compat artifact (optional)")
    parser.add_argument("--stock-only", action="store_true", help="run only fixture positive controls")
    parser.add_argument("--require-retirement", action="store_true",
                        help="exit 3 after recording the known non-parity boundaries")
    parser.add_argument("receipt", type=Path, help="new file; existing receipts are never overwritten")
    args = parser.parse_args()
    profiles = {p: getattr(args, p.replace("-", "_")) for p in PROFILES}
    if args.stock_only:
        require(not args.legacy_compat and not any(profiles[p] for p in PROFILES[1:]),
                "--stock-only excludes profile binaries")
        require(not args.require_retirement, "--require-retirement requires actual profiles")
    else:
        require(all(profiles.values()), "provide each profile or choose --stock-only")
    if args.legacy_compat:
        profiles[COMPAT] = args.legacy_compat
    require(not args.receipt.exists(), f"receipt exists: {args.receipt}")
    stock_version = subprocess.check_output([args.stock, "--version"], timeout=15).strip()
    require(stock_version == b"weaver 0.29.0", stock_version)
    with TemporaryDirectory(prefix="weaver-engine-disposition-") as temporary:
        report = matrix({p: path for p, path in profiles.items() if path}, Path(temporary))
    report.update(
        schemaVersion=1,
        runnerSha256=file_digest(Path(__file__)),
        status="stock-controls-only" if args.stock_only else "blocked",
        claim="bounded runtime workflow disposition; not dependency reachability or full parity",
        remainingBlockers=BLOCKERS,
    )
    with args.receipt.open("x", encoding="utf-8") as stream:
        json.dump(report, stream, indent=2, sort_keys=True)
        stream.write("\n")
    return 3 if args.require_retirement else 0


if __name__ == "__main__":
    raise SystemExit(main())
