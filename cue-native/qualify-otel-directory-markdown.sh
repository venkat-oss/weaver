#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

# Run with pinned stock and a separately built candidate. The original local
# YAML enters the candidate directly; the stock publication is an oracle only.
set -eu
cd "$(dirname "$0")/.."
exec python3 - <<'PY'
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
from tempfile import TemporaryDirectory

pin = "40f160908195fe8042daeaddfdc6e7e2036aa986"
stock = Path(shutil.which(os.getenv("WEAVER", "weaver"))).resolve(strict=True)
candidate = Path(os.environ["WEAVER_CLI"]).resolve(strict=True)
assert not stock.samefile(candidate)
assert subprocess.check_output([stock, "--version"], text=True).strip() == "weaver 0.29.0"

def tree(path):
    return {p.relative_to(path).as_posix(): p.read_bytes() for p in path.rglob("*") if p.is_file()}

with TemporaryDirectory(prefix="weaver-directory-otel-") as directory:
    root = Path(directory)
    archive = subprocess.check_output(["git", "-C", os.environ["WEAVER_PACKAGES"],
        "archive", pin, "templates/docs/markdown"], timeout=30)
    with tarfile.open(fileobj=io.BytesIO(archive), mode="r:") as source:
        source.extractall(root, filter="data")
    fixture = root / "templates/docs/markdown/tests/snippets"
    # Stock's explicit --config can also replace the generator's
    # template config, yielding success with no files. Use only isolated
    # project config discovery and leave the official template intact.
    (root / ".weaver.toml").touch()
    source = fixture / "registry"
    original = tree(source)
    stock_flags = ("--templates", root / "templates", "--params", fixture / "params.yaml")
    native_target = "cue-otel-signals-markdown"
    stock_target = "docs/markdown"

    def run(binary, *args):
        return subprocess.run(
            [binary, "--quiet", "registry", *args, "--diagnostic-format", "json"],
            cwd=root, capture_output=True, timeout=300,
        )

    stock_pages = root / "stock"
    stock_gen = run(stock, "generate", "--v2", "-r", source, "--skip-policies",
                    *stock_flags, stock_target, stock_pages)
    assert stock_gen.returncode == 0, stock_gen
    assert len(tree(stock_pages)) == 8 and tree(stock_pages) == tree(fixture / "expected")
    native_pages = root / "native"
    generation = ("generate", "--v2", "-r", source, "--skip-policies", native_target, native_pages)
    gen = run(candidate, *generation)
    assert gen.returncode == 0 and b"UnstableFileFormat" in gen.stderr, gen
    assert tree(native_pages) == tree(stock_pages)
    def fingerprints(path):
        return {
            p.relative_to(path).as_posix(): (p.stat().st_ino, p.stat().st_mtime_ns)
            for p in (path, *path.rglob("*"))
        }

    published = fingerprints(native_pages)
    rerun = run(candidate, *generation)
    assert rerun.returncode == 1 and not rerun.stdout, rerun
    assert tree(native_pages) == tree(stock_pages) and fingerprints(native_pages) == published

    stock_snips = root / "stock-snippets"
    native_snips = root / "native-snippets"
    shutil.copytree(fixture / "markdown", stock_snips)
    shutil.copytree(fixture / "markdown", native_snips)
    stock_update = run(stock, "update-markdown", "--v2", "-r", source, *stock_flags,
                       "--target", stock_target, stock_snips)
    assert stock_update.returncode == 0 and tree(stock_snips) == tree(fixture / "expected-markdown")
    update = ("update-markdown", "--v2", "-r", source, "--target", native_target, native_snips)
    stale = run(candidate, *update, "--dry-run")
    assert stale.returncode == 1 and b"UnstableFileFormat" in stale.stderr, stale
    assert tree(native_snips) == tree(fixture / "markdown")
    updated = run(candidate, *update)
    assert updated.returncode == 0 and b"UnstableFileFormat" in updated.stderr, updated
    expected = tree(stock_snips)
    assert expected["myapp.md"].count(b"<!-- weaver ") == 5 and tree(native_snips) == expected
    fresh = run(candidate, *update, "--dry-run")
    assert fresh.returncode == 0, fresh
    path = native_snips / "myapp.md"
    os.utime(path, ns=(1234567890123456789, 1234567890123456789))
    current = run(candidate, *update)
    assert current.returncode == 0 and path.stat().st_mtime_ns == 1234567890123456789, current
    assert tree(native_snips) == expected and tree(source) == original

    no_output = root / "refused" / "out"
    model = root / "with-sidecar"
    shutil.copytree(source, model)
    (model / "registry-policy.cue").write_text('package registry\npackagePolicy: {}\n')
    malformed = root / "with-malformed-document"
    shutil.copytree(source, malformed)
    (malformed / "zz-late.yaml").write_text("file_format: definition/2\nmetrics: [\n")
    refusals = (
        (("generate", "--v2", "-r", malformed, "--skip-policies", native_target, no_output),
         b"zz-late.yaml"),
        (("update-markdown", "--v2", "-r", malformed, "--target", native_target, native_snips),
         b"zz-late.yaml"),
        (("generate", "--v2", "-r", model, "--skip-policies", native_target, no_output),
         b"registry-policy.cue sidecar"),
        (("generate", "--v2", "-r", source, native_target, no_output), b"--skip-policies"),
        (("generate", "--v2", "-r", source, "--skip-policies", *stock_flags, native_target, no_output),
         b"do not accept Jinja templates"),
        (("generate", "--v2=false", "-r", source, "--skip-policies", native_target, no_output),
         b"requires --v2"),
        (("generate", "--v2", "--skip-policies", native_target, no_output),
         b"explicit -r local directory"),
        (("update-markdown", "--v2", "-r", model, "--target", native_target, native_snips),
         b"registry-policy.cue sidecar"),
        ((*update, "--params", fixture / "params.yaml"), b"do not support legacy templates"),
    )
    for args, message in refusals:
        failed = run(candidate, *args)
        assert failed.returncode == 1 and message in failed.stderr, failed
        assert not no_output.parent.exists() and tree(native_snips) == expected

print("Pinned original V2 directory: exact eight generated pages and five updated markers, dry-run, no-clobber and policy guards.")
PY
