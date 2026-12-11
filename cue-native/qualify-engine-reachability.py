#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Assert the locked CLI's engine dependency matrix, not runtime parity."""

import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess

ROOT = Path(__file__).resolve().parent.parent
FAMILIES = {
    "minijinja": re.compile(r"minijinja(?:-[a-z0-9_-]+)?"),
    "jaq": re.compile(r"jaq-[a-z0-9_-]+"),
    "regorus": re.compile(r"regorus"),
}
ALL = frozenset(FAMILIES)
PROFILES = {
    "default": (None, ALL),
    "legacy-compat": ("crypto-ring,legacy-compat", ALL),
    "no-jq": ("crypto-ring,legacy-jinja,legacy-rego", ALL - {"jaq"}),
    "no-jinja-no-jq": ("crypto-ring,legacy-rego", {"regorus"}),
    "no-rego": ("crypto-ring,legacy-jinja,legacy-jq", ALL - {"regorus"}),
    "engine-free": ("crypto-ring", set()),
}


def run(*argv):
    return subprocess.run(
        argv, cwd=ROOT, check=True, capture_output=True, text=True
    ).stdout.strip()


def names(tree):
    engines = {family: set() for family in FAMILIES}
    for package in tree.splitlines():
        name = package.split()[0]
        for family, pattern in FAMILIES.items():
            if pattern.fullmatch(name):
                engines[family].add(package.removesuffix(" (*)"))
    return {family: sorted(packages) for family, packages in engines.items()}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--target", help="Cargo target to audit (default: host)")
    args = parser.parse_args()
    rustc = run("rustc", "-vV")
    host = next(line.split(": ", 1)[1] for line in rustc.splitlines() if line.startswith("host: "))
    target = args.target or host
    tree_args = (
        "cargo", "tree", "--locked", "--offline", "--package", "weaver",
        "--target", target, "--edges", "normal,build", "--prefix", "none",
        "--format", "{p}",
    )
    rows = {}
    default_tree = None
    for profile, (features, expected) in PROFILES.items():
        opts = () if features is None else ("--no-default-features", "--features", features)
        tree = run(*tree_args, *opts)
        if not tree.startswith("weaver v"):
            raise SystemExit(f"{profile}: graph does not start with the CLI package")
        if profile == "default":
            default_tree = tree
        if profile == "legacy-compat" and tree != default_tree:
            raise SystemExit("legacy-compat: locked CLI package tree differs from default")
        engines = names(tree)
        actual = {family for family, packages in engines.items() if packages}
        if actual != expected:
            raise SystemExit(f"{profile}: expected {sorted(expected)}, observed {sorted(actual)}")
        rows[profile] = {
            "features": features,
            "enginePackages": engines,
            "packageTreeSha256": hashlib.sha256(tree.encode()).hexdigest(),
        }
    print(json.dumps({
        "claim": "locked normal/build dependency reachability, not executable or workflow parity",
        "source": run("git", "rev-parse", "HEAD"),
        "dirty": bool(run("git", "status", "--porcelain")),
        "lockfileSha256": hashlib.sha256((ROOT / "Cargo.lock").read_bytes()).hexdigest(),
        "cargo": run("cargo", "--version"),
        "rustc": rustc,
        "target": target,
        "profiles": rows,
    }, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
