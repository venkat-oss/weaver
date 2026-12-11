#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
exec python3 - <<'PY'
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory

stock = Path(shutil.which(os.environ.get("WEAVER", "weaver"))).resolve(strict=True)
assert hashlib.sha256(stock.read_bytes()).hexdigest() == "480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba"
url = "https://example.test/engine-disposition/1.0.0"
target = "cue-local-schema-url-text"
binaries = [(name, Path(shutil.which(os.environ[name])).resolve(strict=True))
            for name in ("WEAVER_CLI", "WEAVER_ENGINE_FREE_CLI") if os.environ.get(name)]

with TemporaryDirectory(prefix="weaver-local-schema-url-") as tmp:
    root = Path(tmp)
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
    model, templates, generator = (root / name for name in ("model", "templates", "generator"))
    model.mkdir()
    generator.mkdir()
    (model / "manifest.yaml").write_text(
        f"file_format: definition_manifest/2.0\nschema_url: {url}\nstability: stable\n"
    )
    (model / "definition.yaml").write_text("""file_format: definition/2
metrics:
  - {name: app.mode, brief: Application mode., requirement_level: opt_in, stability: stable, instrument: gauge, unit: "1"}
""")
    canonical = root / "canonical.cue"
    declarations = '''
registry: metrics: "app.mode": {
  brief: "Application mode."
  requirement_level: "opt_in"
  stability: "stable"
  instrument: "gauge"
  unit: "1"
}
'''
    canonical.write_text(f'package registry\npublication: {{schema_url: "{url}", stability: "stable"}}\n' + declarations)
    anonymous = root / "no-url.cue"
    anonymous.write_text("package registry\n" + declarations)

    def run(binary, name, output, flags):
        return subprocess.run(
            [binary, "--quiet", "registry", "generate", "--v2", "--diagnostic-format", "json",
             *flags, name, output],
            cwd=root, env=host_env if binary != stock and name == target else None,
            capture_output=True, timeout=20,
        )

    legacy = ("--skip-policies", "-r", model, "-t", templates)
    colors = ("identity", "select")
    for name, selector, value in (("identity", ".", "ctx.schema_url"), ("select", ".schema_url", "ctx")):
        r = templates / "registry" / name
        r.mkdir(parents=True)
        (r / "mode.txt").write_text("mode={{ " + value + " }}\n")
        (r / "weaver.yaml").write_text(
            f"templates:\n  - template: mode.txt\n    filter: {selector}\n    application_mode: single\n"
        )
        out = root / ("stock-" + name)
        got = run(stock, name, out, legacy)
        assert got.returncode == 0 and not got.stdout, got
        assert [(p.name, p.read_bytes()) for p in out.iterdir()] == [("mode.txt", f"mode={url}".encode())]

    for label, binary in binaries:
        flags = ("--skip-policies", "--cue-file", canonical, "-t", generator)
        g = generator / "generator.cue"
        final = root / (label + "-native")
        denied = root / (label + "-absent")
        previous = root / (label + "-previous")
        previous.mkdir()
        sentinel = previous / "mode.txt"
        sentinel.write_text("preserve me")
        before = sentinel.stat().st_ino, sentinel.stat().st_mtime_ns, sentinel.read_bytes()

        def author(body):
            g.write_text("package generator\n" + body)

        def refuses(*, reason, args=flags, output=denied):
            p = run(binary, target, output, args)
            assert p.returncode != 0 and not p.stdout and reason.encode() in p.stderr, p
            assert not denied.exists() and not (root / "escape").exists()
            assert (sentinel.stat().st_ino, sentinel.stat().st_mtime_ns, sentinel.read_bytes()) == before

        for name, view, value in (("identity", "generatorInput", "ctx.schema_url"),
                                  ("select", "generatorInput.schema_url", "ctx")):
            author("let ctx = " + view + '\ngeneratorOutput: mode_txt: "mode=\\(' + value + ')"\n')
            out = final / name
            p = run(binary, target, out, flags)
            assert p.returncode == 0 and not (p.stdout or p.stderr), p
            assert {x.name: x.read_bytes() for x in out.iterdir()} == {
                "mode.txt": (root / ("stock-" + name) / "mode.txt").read_bytes()
            }
        p = run(binary, target, previous, flags)
        assert p.returncode == 1 and not p.stdout, p
        failures = json.loads(p.stderr)
        failed_write, = [row["error"]["OutputWrite"] for row in failures]
        assert failed_write["path"] == str(previous)
        assert (sentinel.stat().st_ino, sentinel.stat().st_mtime_ns, sentinel.read_bytes()) == before
        refuses(reason="optional field: publication", args=("--skip-policies", "--cue-file", anonymous, "-t", generator))
        refuses(reason="cannot enforce Weaver policies", args=flags[1:])
        policy = root / "deny.cue"
        policy.write_text(
            'package registry\npackagePolicy: rules: generator_denial: {\n'
            'select: {kind: "schema_publication", schema_url: "' + url + '"}\n'
            'diagnostic: {level: "violation", message: "Generator publication refused."}\n}\n'
        )
        refuses(reason="Generator publication refused.", args=(*flags[1:], "--cue-policy-file", policy))
        refuses(reason="field not allowed", args=(*flags, "-D", "undeclared=true"))
        for invalid in (
            'generatorOutput: "../escape": "blocked"',
            'generatorOutput: another_file: "blocked"',
            'generatorInput: registry: "blocked"',
        ):
            author('generatorOutput: mode_txt: "bounded"\n' + invalid)
            refuses(reason="field not allowed")
        author('generatorInput: schema_url: "https://example.test/contradiction/1.0.0"\n'
               'generatorOutput: mode_txt: "bounded"\n')
        refuses(reason="conflicting values")
        author('generatorOutput: {}\n')
        refuses(reason="field is required")
        g.unlink()
        g.symlink_to(canonical)
        refuses(reason="expected a regular CUE file")
        g.unlink()

        # The unrelated stock target remains stock in compiled default and a
        # real legacy-template refusal without engines.
        for name in colors:
            maintained = root / (label + "-legacy-" + name)
            original = run(binary, name, maintained, legacy)
            if label == "WEAVER_CLI":
                assert original.returncode == 0 and not original.stdout, original
                assert {p.name: p.read_bytes() for p in maintained.iterdir()} == {
                    "mode.txt": (root / ("stock-" + name) / "mode.txt").read_bytes()
                }
            else:
                assert original.returncode != 0 and not original.stdout, original
                assert b"Jinja templates are unavailable" in original.stderr and not maintained.exists()

print("Pinned stock identity and selector artifacts locked; qualified requested native CLI profiles.")
PY
