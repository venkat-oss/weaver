#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
stock=$(realpath "$(command -v "${WEAVER:-weaver}")")
cue=$(realpath "$(command -v "${CUE:-cue}")")
native=""
if [ "${1:-}" != "--direct-only" ]; then
    native=$(realpath "${WEAVER_CLI:-target/debug/weaver}")
fi
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
package=policies/check/naming_conventions
git -C "${WEAVER_PACKAGES:?pinned packages checkout required}" archive     40f160908195fe8042daeaddfdc6e7e2036aa986 "$package" diagnostic_templates >"$tmp/corpus.tar"
tar -xf "$tmp/corpus.tar" -C "$tmp"
ROOT=$PWD python3 - "$tmp" "$stock" "$cue" "$native" "$package" <<'PY'
import copy
import json
import os
from pathlib import Path
import subprocess
import sys

work, stock, cue = map(Path, sys.argv[1:4])
native = sys.argv[4]
package = work / sys.argv[5]
root = Path(os.environ["ROOT"])
source = root / "cue-native"
template = work / "diagnostic_templates"
fixture = package / "tests/enum_member_id_collision/current/model.yaml"
config = work / "weaver.toml"
config.write_text("# explicit empty configuration\n")
native_work = work / "native-runtime"
native_work.mkdir()
stock_args = [stock, "--quiet", "--config", config, "registry", "check", "--v2",
              "-p", package, "--diagnostic-format", "json", "--diagnostic-stdout",
              "--diagnostic-template", template]
native_args = [native, "--quiet", "--config", config, "registry", "check", "--v2",
               "--diagnostic-format", "json", "--diagnostic-stdout",
               "--cue-authoring-enum-file"]
env = dict(os.environ)
env["PATH"] = str(cue.parent) + os.pathsep + env["PATH"]

def run(args, code=0, cli=True):
    # The stock oracle needs its extracted legacy diagnostic templates.
    # The native executable must not auto-discover them from its CWD.
    cwd = native_work if native and str(args[0]) == native else work
    proc = subprocess.run(args, capture_output=True, cwd=cwd, env=env, timeout=60)
    assert proc.returncode == code, (args, proc.returncode, proc.stdout, proc.stderr)
    if cli:
        assert not proc.stderr, (args, proc.stderr)
    return proc

assert run([stock, "--version"]).stdout == b"weaver 0.29.0\n"
model = json.loads(run([cue, "export", fixture]).stdout)

def violations(output, *, built_in=False):
    rows = json.loads(output) if output else []
    found = []
    for row in rows:
        error = row["error"]
        v = error.get("violation")
        if v and v["type"] == "PolicyFinding":
            if built_in:
                assert error["provenance"] == "cue-authored-enum", row
            found.append({k: v[k] for k in ("id", "context", "message", "level")})
        else:
            assert not built_in and row["diagnostic"]["severity"] == "Warning", row
    return found

def normalized(v):
    return sorted(json.dumps(row, sort_keys=True) for row in v)

def stage(label, definition, counts, *, raw_bytes=None):
    folder = work / label
    folder.mkdir()
    yaml = folder / "model.yaml"
    yaml.write_bytes(raw_bytes if raw_bytes is not None else json.dumps(definition).encode())
    data = work / f"{label}.cue"
    run([cue, "import", "-p", "registry", "--list", "-l", "authoredEnumDocuments:",
         "yaml:", yaml, "-o", data])
    inputs = [source / f"{f}.cue" for f in ("registry", "materialized", "package-policy",
                                           "authored-enum-policy")]
    direct = json.loads(run([cue, "export", *inputs, data, "-e", "authoredEnumCheck"]).stdout)
    assert direct["validated"] == definition, (label, direct, definition)
    expect = violations(run([*stock_args, "-r", folder], 1 if counts else 0).stdout)
    assert len(expect) == counts, (label, expect)
    assert normalized(expect) == normalized(direct["findings"]), (label, expect, direct)
    if native:
        result = run([*native_args, yaml], 1 if counts else 0)
        assert normalized(violations(result.stdout, built_in=True)) == normalized(expect), (
            label, result.stdout, expect,
        )
        if not expect:
            assert result.stdout == b""
    return yaml

def derive(label, counts, **overrides):
    cfg = copy.deepcopy(model)
    attr, = cfg["attributes"]
    a, b = attr["type"]["members"]
    for member, changes in zip((a, b), overrides.values()):
        member.update(changes)
    return stage(label, cfg, counts)

good_input = stage("locked-id", model, 2, raw_bytes=fixture.read_bytes())
derive("duplicate-record", 3, first={}, second=model["attributes"][0]["type"]["members"][0])
derive("excluded-member", 1, first={}, second={"annotations": {"code_generation": {"exclude": True}}})
derive("deprecated-member", 2, first={}, second={"value": "value1", "deprecated": {
    "reason": "obsoleted", "note": "No longer used.",
}})
derive("unique-id-colliding-constant", 2, first={"id": "foo.bar"}, second={"id": "foo_bar"})
derive("valid-unique", 0, first={}, second={"id": "other"})

# Distinct IDs isolate value equality. Reinterpreting -0123 as octal
# would hide the stock duplicate with -123 and invent one with -83.
scalar_enum = fixture.read_bytes().replace(b"id: member", b"id: two", 1)
for label, left, right, count, ambiguous in (
    ("decimal-collision", b"-0123", b"-123", 2, True),
    ("octal-false-collision", b"-0123", b"-83", 0, True),
    ("quoted-values", b'"-0123"', b'"-123"', 0, False),
):
    folder = work / label
    folder.mkdir()
    yaml = folder / "model.yaml"
    data = scalar_enum.replace(b"value: value1", b"value: " + left).replace(
        b"value: value2", b"value: " + right)
    yaml.write_bytes(data)
    stat = yaml.stat()
    expected = violations(run([*stock_args, "-r", folder], 1 if count else 0).stdout)
    assert len(expected) == count, (label, expected)
    assert all(row["id"] == "naming_convention_enum_member_collision" for row in expected)
    if native:
        result = run([*native_args, yaml], 1 if ambiguous else 0)
        if ambiguous:
            rows = json.loads(result.stdout)
            assert rows and all("Config" in row["error"] for row in rows), (label, rows)
            assert b"ambiguous leading-zero YAML integer" in result.stdout, (label, rows)
            assert b"naming_convention_enum_member_collision" not in result.stdout
        else:
            assert not result.stdout
    after = yaml.stat()
    assert yaml.read_bytes() == data and (after.st_ino, after.st_mtime_ns) == (
        stat.st_ino, stat.st_mtime_ns)
    assert list(folder.iterdir()) == [yaml] and not list(native_work.iterdir())

if native:
    def refused(file, extra=()):
        result = run([*native_args, file, *extra], 1)
        rows = json.loads(result.stdout)
        assert rows and all("Config" in e["error"] for e in rows), (file, rows)
        assert b"naming_convention_enum_member_collision" not in result.stdout

    malformed = work / "malformed.yaml"
    malformed.write_bytes(fixture.read_bytes().replace(
        b"    type:\n", b"    examples: {invalid: 1}\n    type:\n", 1))
    refused(malformed)
    mixed = work / "mixed.yaml"
    mixed.write_bytes(fixture.read_bytes() + b"""
  - key: other.scalar
    type: string
    examples: [sound]
    brief: A well-formed declaration outside this enum-only scope.
    stability: stable
""")
    refused(mixed)
    unscoped = work / "unscoped.yaml"
    unscoped.write_bytes(fixture.read_bytes() + b"\nmetrics: []\n")
    refused(unscoped)
    multi = work / "multi.yaml"
    multi.write_bytes(fixture.read_bytes() + b"\n---\n" + fixture.read_bytes())
    refused(multi)
    duplicate_key = work / "duplicate.yaml"
    duplicate_key.write_bytes(fixture.read_bytes().replace(
        b"    stability: stable\n", b"    stability: stable\n    stability: stable\n", 1))
    refused(duplicate_key)
    refused(good_input, ["--skip-policies"])
print("Exact pinned stock enum collision findings after typed authored CUE validation; strict registry remains separate.")
PY
