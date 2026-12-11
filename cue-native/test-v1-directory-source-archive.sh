#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
exec python3 - <<'PY'
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile

native = Path(os.environ["WEAVER_CLI"]).resolve()
fixture = Path(os.environ["WEAVER_SEMCONV_V140"]).resolve()
pin = "7fe537301d17919af7d7eb65b32e9be35da2c497"
with tempfile.TemporaryDirectory() as d:
    work = Path(d)
    cfg = work/"empty.toml"
    cfg.touch()
    sentinel = work/"archive.json"
    sentinel.write_text("occupied\n")
    pristine = {}
    source = work/"model"
    for k in ("android/registry.yaml", "android/deprecated/registry-deprecated.yaml",
              "error/registry.yaml"):
        pristine[k] = subprocess.check_output(["git", "-C", fixture, "show", f"{pin}:model/{k}"])
        path = source/k
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(pristine[k])

    base = [native, "--quiet", "--config", cfg, "registry", "check",
            "-r", source, "--skip-policies"]
    flags = ["--cue-v1-directory", "--cue-v1-recursive"]
    archive = ["--cue-v1-source-archive", "json"]
    def run(args, ok=True):
        result = subprocess.run([*base, *args], cwd=work, capture_output=True, timeout=30)
        assert (result.returncode == 0) == ok, result
        return result.stdout, result.stderr
    a, err = run([*flags, *archive])
    assert not err, err
    parsed = json.loads(a)
    assert parsed["inventory"] == sorted(pristine)
    assert parsed["format"] == "weaver-authored-source/1"
    for row in parsed["sources"]:
        actual = row["raw_utf8"].encode()
        assert actual == pristine[row["path"]]
        assert row["sha256"] == hashlib.sha256(actual).hexdigest()
        assert row["byte_length"] == len(actual)
    assert run(flags)[0] == b""
    assert run([*flags, "--cue-v1-source-archive", "yaml"], ok=False)[0] == b""
    assert run(archive, ok=False)[0] == b""
    broken = source/"error/registry.yaml"
    broken.write_text("groups: []\ngroups: []\n")
    assert run([*flags, *archive], ok=False)[0] == b""
    assert sentinel.read_text() == "occupied\n"
    assert not (work/"resolved.yaml").exists()
    assert sorted(x.name for x in work.iterdir()) == ["archive.json", "empty.toml", "model"]
print("V1 directory archive preserved exact raw and left filesystem outputs untouched.")
PY
