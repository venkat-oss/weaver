#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
exec python3 - <<'PY'
from concurrent.futures import ThreadPoolExecutor
import stat
import sys
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

repo = Path.cwd()
cue = Path(shutil.which(os.getenv("CUE", "cue"))).resolve(strict=True)
stock = Path(shutil.which(os.getenv("WEAVER", "weaver"))).resolve(strict=True)
assert hashlib.sha256(stock.read_bytes()).hexdigest() == "480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba"
url = "https://example.test/flat-generator/1.0.0"
contract = (repo / "cue-native/local-flat-files.cue").read_text()
binaries = [(name, Path(shutil.which(os.environ[name])).resolve(strict=True))
            for name in ("WEAVER_CLI", "WEAVER_ENGINE_FREE_CLI") if os.environ.get(name)]
author = r'''
package generator
generatorOutput: {
    version: "weaver.generator.files/v1"
    files: [
      {path: "summary.txt", contents: "\(generatorParameters.heading): \(generatorInput.schema_url)"},
      if generatorParameters.include_details {
        {path: "selected.txt", contents: "selected=\(generatorInput.schema_url)"},
      },
    ]
}
'''

with tempfile.TemporaryDirectory(prefix="weaver-flat-probe-") as work:
    root = Path(work)
    # Require every production CUE invocation to override the inherited
    # registry and use a private per-stage cache, including model/policy vet.
    host_env = None
    if binaries and os.name == "posix":
        real_cue = str(Path(shutil.which("cue")).resolve(strict=True))
        wrapper = root / "cue-wrapper"
        wrapper.mkdir()
        launcher = wrapper / "cue"
        launcher.write_text(
            '#!/bin/sh\n'
            'test "$CUE_REGISTRY" = none && test "$CUE_CACHE_DIR" = "$PWD/cue-cache" || exit 86\n'
            'exec "$WEAVER_TEST_REAL_CUE" "$@"\n'
        )
        launcher.chmod(0o700)
        host_env = {
            **os.environ,
            "PATH": str(wrapper) + os.pathsep + os.environ["PATH"],
            "WEAVER_TEST_REAL_CUE": real_cue,
            "CUE_REGISTRY": "example.test",
            "CUE_CACHE_DIR": str(root / "inherited-cache"),
        }
    (root / ".weaver.toml").touch()
    model = root / "model"
    model.mkdir()
    model.joinpath("manifest.yaml").write_text(
        f"file_format: definition_manifest/2.0\nschema_url: {url}\nstability: stable\n"
    )
    model.joinpath("fixture.yaml").write_text(
        'file_format: definition/2\nmetrics:\n'
        '  - {name: app.mode, brief: Mode., requirement_level: opt_in, stability: stable, instrument: gauge, unit: "1"}\n'
    )
    stock_target = root / "templates/registry/two-file"
    stock_target.mkdir(parents=True)
    stock_target.joinpath("summary.txt").write_text("{{ params.heading }}: {{ ctx.schema_url }}\n")
    stock_target.joinpath("selected.txt").write_text("selected={{ ctx }}\n")
    stock_target.joinpath("weaver.yaml").write_text('''params:
  include_details: false
  heading: Default
templates:
  - template: summary.txt
    filter: .
    application_mode: single
  - template: selected.txt
    filter: .schema_url
    when: "$params.include_details == true"
    application_mode: single
''')
    canonical = root / "registry.cue"
    canonical.write_text('package registry\npublication: {schema_url: "' + url + '", stability: "stable"}\n'
                         'registry: metrics: "app.mode": {brief: "Mode.", requirement_level: "opt_in", '
                         'stability: "stable", instrument: "gauge", unit: "1"}\n')
    subprocess.run([cue, "vet", "-c", repo / "cue-native/registry.cue", canonical],
                   check=True, capture_output=True, timeout=20)
    canonical_url = json.loads(subprocess.check_output([
        cue, "export", repo / "cue-native/registry.cue", canonical,
        "-e", "resolvedRegistry.publication.schema_url",
    ], timeout=20))
    stage = root / "evaluate"
    stage.mkdir()
    stage.joinpath("contract.cue").write_text(contract)
    env = {k: v for k, v in os.environ.items() if not k.startswith("WEAVER_")}
    env.update(CUE_REGISTRY="none", CUE_CACHE_DIR=str(stage / "cache"), TERM="dumb", NO_COLOR="1")

    def evaluate(code, params, extra_input=""):
        stage.joinpath("generator.cue").write_text(code)
        context = {"version": "weaver.generator.context/v1", "schema_url": canonical_url}
        stage.joinpath("input.cue").write_text(
            f"package generator\ngeneratorInput: {json.dumps(context)}\n"
            f"generatorParameters: {json.dumps(params)}\n{extra_input}\n"
        )
        got = subprocess.run([cue, "export", "--out", "json", "contract.cue", "input.cue", "generator.cue"],
                             cwd=stage, env=env, capture_output=True, timeout=20)
        return got

    def files(path):
        return {p.name: p.read_bytes() for p in path.iterdir()}

    native_templates = root / "native-templates"
    native_templates.mkdir()
    generator = native_templates / "generator.cue"
    generator.write_text(author)

    def host(binary, output, params, source=canonical, policy=None):
        flags = [word for key, value in params.items() for word in ("-D", f"{key}={json.dumps(value)}")]
        policy_flags = ["--skip-policies"] if policy is None else ["--cue-policy-file", policy]
        return subprocess.run(
            [binary, "--quiet", "registry", "generate", "--v2", *policy_flags,
             "--diagnostic-format", "json", "--cue-file", source, "-t", native_templates,
             *flags, "cue-local-flat-files", output],
            cwd=root, env=host_env, capture_output=True, timeout=25,
        )

    for included in (True, False):
        args = ["-D", "heading=Source"] + (["-D", "include_details=true"] if included else [])
        why = "on" if included else "off"
        dst = "legacy-" + why
        rendered = subprocess.run(
            [stock, "--quiet", "registry", "generate", "--v2", "--skip-policies",
             "--diagnostic-format", "json", "-r", model, "-t", "templates", *args, "two-file", dst],
            cwd=root, env=env, capture_output=True, timeout=20,
        )
        assert rendered.returncode == 0 and not rendered.stdout, rendered
        params = {"heading": "Source", **({"include_details": True} if included else {})}
        got = evaluate(author, params)
        assert got.returncode == 0 and not got.stderr, got
        plan = json.loads(got.stdout)["generatorOutput"]
        assert len(plan["files"]) == (2 if included else 1)
        assert {entry["path"]: entry["contents"].encode() for entry in plan["files"]} == files(root / dst)
        for label, binary in binaries:
            out = root / (label + "-" + why)
            actual = host(binary, out, params)
            if sys.platform != "linux":
                assert actual.returncode != 0 and b"Linux atomic no-replace" in actual.stderr, actual
                assert not out.exists()
                continue
            assert actual.returncode == 0 and not (actual.stdout or actual.stderr), actual
            assert files(out) == files(root / dst)
            previous = files(out)
            inode = out.stat().st_ino
            replaced = host(binary, out, params)
            assert replaced.returncode != 0 and not replaced.stdout and b"already exists" in replaced.stderr, replaced
            assert files(out) == previous and out.stat().st_ino == inode
    params = {"heading": "Source", "include_details": True}
    invalid = [
        (author.replace('"selected.txt"', '"../escape.txt"'), params, "", b"invalid value"),
        (author.replace('"selected.txt"', '"summary.txt"'), params, "", b"duplicate file path"),
        (author.replace('"selected.txt"', '"aux.txt"'), params, "", b"reserved name"),
        (author, {**params, "include_details": "true"}, "", b"conflicting values"),
        (author, {**params, "typo": True}, "", b"field not allowed"),
        (author, params, 'generatorInput: schema_url: "other"', b"conflicting values"),
        (author.replace("generator.files/v1", "generator.files/v0"), params, "", b"conflicting values"),
    ]
    for code, options, extra, reason in invalid:
        refused = evaluate(code, options, extra)
        assert refused.returncode != 0 and not refused.stdout and reason in refused.stderr, refused
        assert not (root / "escape.txt").exists() and not (root / "refused-output").exists()
    if sys.platform == "linux":
        for label, binary in binaries:
            out = root / (label + "-refused")
            previous = root / (label + "-on")
            previous_bytes = files(previous)
            for code, options, extra, reason in invalid:
                generator.write_text(code + extra)
                refused = host(binary, out, options)
                assert refused.returncode != 0 and not refused.stdout and reason in refused.stderr, refused
                assert not out.exists() and files(previous) == previous_bytes
            generator.write_text(author)
            policy = root / "deny.cue"
            policy.write_text(
                'package registry\npackagePolicy: rules: generator_denial: {\n'
                'select: {kind: "schema_publication", schema_url: "' + url + '"}\n'
                'diagnostic: {level: "violation", message: "Generator publication refused."}\n}\n'
            )
            denied = host(binary, out, params, policy=policy)
            assert denied.returncode != 0 and not denied.stdout and b"Generator publication refused." in denied.stderr, denied
            assert not out.exists() and files(previous) == previous_bytes
            dangling = root / (label + "-dangling")
            dangling.symlink_to(out)
            blocked = host(binary, dangling, params)
            assert blocked.returncode != 0 and dangling.is_symlink() and not out.exists(), blocked
            absent_parent = root / (label + "-no-parent")
            absent = host(binary, absent_parent / "out", params)
            assert absent.returncode != 0 and not absent_parent.exists(), absent

            for alias in (str(out) + "/", str(root) + "/./" + out.name,
                          str(root) + "//" + out.name, str(root / "native-templates") + "/../" + out.name):
                ambiguous = host(binary, alias, params)
                assert ambiguous.returncode != 0 and b"unambiguous output path" in ambiguous.stderr, ambiguous
                assert not out.exists()
            shared = root / (label + "-shared")
            shared.mkdir()
            shared.chmod(0o777)
            unsafe_parent = host(binary, shared / "out", params)
            assert unsafe_parent.returncode != 0 and b"caller-owned" in unsafe_parent.stderr, unsafe_parent
            assert not list(shared.iterdir())

            generator.unlink()
            os.mkfifo(generator)
            fifo = host(binary, out, params)
            assert fifo.returncode != 0 and b"expected a regular CUE file" in fifo.stderr, fifo
            generator.unlink()
            generator.write_text(author + "//" + "a" * 262_144)
            oversized = host(binary, out, params)
            assert oversized.returncode != 0 and b"CUE source exceeds 256 KiB" in oversized.stderr, oversized
            generator.write_text(author)
            pipe_model = root / (label + "-pipe.cue")
            os.mkfifo(pipe_model)
            fifo_model = host(binary, out, params, source=pipe_model)
            assert fifo_model.returncode != 0 and b"expected a regular CUE file" in fifo_model.stderr, fifo_model
            assert not out.exists()

            contended = root / (label + "-contended")
            with ThreadPoolExecutor(max_workers=2) as pool:
                racers = [pool.submit(host, binary, contended, params) for _ in range(2)]
                won, lost = sorted((p.result() for p in racers), key=lambda p: p.returncode)
            assert won.returncode == 0 and not (won.stdout or won.stderr), won
            assert lost.returncode != 0 and not lost.stdout and b"already exists" in lost.stderr, lost
            assert files(contended) == previous_bytes
            assert stat.S_IMODE(contended.stat().st_mode) == 0o700
            assert not list(root.glob(".weaver-flat-*"))
    assert not list(root.glob(".weaver-flat-*"))

print("Pinned stock parity, closed CUE plan, and requested host profile controls passed.")
PY
