#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
cue_bin=$(realpath "$(command -v "${CUE:-cue}")")
stock=$(realpath "$(command -v "${WEAVER:-weaver}")")
native=$(realpath "$(command -v "${WEAVER_CLI:-target/debug/weaver}")")
test "$("$stock" --version)" = "weaver 0.29.0"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
package=policies/check/naming_conventions
case_id=naming_conventions/enum_member_id_collision
mkdir "$tmp/corpus"
git -C "${WEAVER_PACKAGES:?set WEAVER_PACKAGES to the pinned policy corpus checkout}" archive \
    40f160908195fe8042daeaddfdc6e7e2036aa986 "$package" diagnostic_templates >"$tmp/corpus.tar"
tar -xf "$tmp/corpus.tar" -C "$tmp/corpus"

python3 - "$tmp" "$cue_bin" "$stock" "$native" "$package" "$case_id" <<'PY'
import json
import os
from pathlib import Path
from runpy import run_path
import subprocess
import sys

work, cue, stock, native = map(Path, sys.argv[1:5])
package, case_id = sys.argv[5:]
repo = Path.cwd()
corpus = work / "corpus"
fixture = corpus / package / "tests" / case_id.rsplit("/", 1)[1]
model = fixture / "current/model.yaml"
env = {**os.environ, "NO_COLOR": "1"}
env.pop("UPDATE_EXPECTED", None)

def run(*args, status=0):
    argv = list(map(str, args))
    result = subprocess.run(argv, cwd=work, env=env, capture_output=True, timeout=60)
    if result.returncode != status:
        raise AssertionError(
            f"{argv}: wanted exit {status}, got {result.returncode}: "
            f"{result.stdout[-2000:]!r} {result.stderr[-2000:]!r}"
        )
    return result

# Preserve the exact stock case, including its two separately reported late
# findings. CUE protects stable member identity in the data model instead;
# refusing earlier is intentional and isn't exact policy-diagnostic parity.
ledger = json.loads((repo / "cue-native/testdata/official-policy/ledger.json").read_text())
row, = [r for r in ledger["cases"] if r["id"] == case_id]
assert row["stage"] == "policy" and row["status"] == 1 and row["findings"] == 2
run_path(str(repo / "cue-native/qualify-official-policy.py"))["qualify"](
    row, stock, corpus, fixture, work / "stock-evidence"
)

imp = run(cue, "export", repo / "cue-native/registry.cue",
          repo / "cue-native/import-v2.cue", model, "-l", "source:",
          "-e", "registry", status=1)
assert not imp.stdout and b"_memberIDs" in imp.stderr and b"list.UniqueItems" in imp.stderr

# Exercise the CLI's CUE authoring path without first running the rejecting
# importer; adapt only the enclosing key shape, not the fixture content.
definition = json.loads(run(cue, "export", model).stdout)
attribute, = definition["attributes"]
key = attribute.pop("key")
members = attribute["type"]["members"]
assert key == "test.enum"
assert [m["id"] for m in members] == ["member", "member"]
assert [m["value"] for m in members] == ["value1", "value2"]

def write_input(name):
    data = work / f"{name}.json"
    data.write_text(json.dumps({"registry": {"attributes": {key: attribute}},
                               "publication": {
                                   "schema_url": "https://test.example/schemas/1.0.0",
                                   "stability": "stable",
                               }}))
    target = work / f"{name}.cue"
    run(cue, "import", "-p", "registry", data, "-o", target)
    return target

bad = write_input("duplicate")
members[1]["id"] = "other"
good = write_input("unique")
tools = work / "bin"
tools.mkdir()
(tools / "cue").symlink_to(cue.resolve())
env["PATH"] = str(tools) + os.pathsep + env.get("PATH", os.defpath)
(work / "weaver.toml").write_text("# Intentionally empty configuration.\n")
cli = [native, "--quiet", "--config", "weaver.toml", "registry"]
opts = ["--v2", "--skip-policies", "--diagnostic-format", "json", "--diagnostic-stdout"]
pack = ["package", *opts, "--resolved-registry-uri", "resolved.yaml"]

def assert_refuses(command, *args):
    result = run(*cli, command, *args, status=1)
    assert not result.stderr
    records = json.loads(result.stdout)
    error, = [r["error"] for r in records]
    message = error["Config"]["error"]
    for text in ("cue vet failed", key, "_memberIDs", "list.UniqueItems", '["member","member"]'):
        assert text in message, text
    assert "violation" not in error, "structural rejections aren't policy findings"

assert_refuses("check", *opts, "--cue-file", bad)
refused = work / "refused"
assert_refuses(*pack, "--cue-file", bad, "-o", refused)
assert not refused.exists()
refused.mkdir()
sentinels = {"manifest.yaml": b"keep manifest\n", "resolved.yaml": b"keep payload\n"}
for name, data in sentinels.items():
    (refused / name).write_bytes(data)
assert_refuses(*pack, "--cue-file", bad, "-o", refused)
assert {p.name: p.read_bytes() for p in refused.iterdir()} == sentinels

run(*cli, "check", *opts, "--cue-file", good)
run(*cli, *pack, "--cue-file", good, "-o", work / "unique")
wire = json.loads(run(cue, "export", work / "unique/resolved.yaml").stdout)
entry, = wire["attribute_catalog"]
assert entry["type"]["members"] == members
print("Enum member ID boundary: exact stock late findings; native structural refusal before publication, even with policies skipped.")
PY
