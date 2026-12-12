#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Original pinned entity YAML -> native page/snippet parity; optional built route."""
import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile

repo = Path(os.environ["WEAVER_SOURCE_REPO"]).resolve()
packages = Path(os.environ["WEAVER_PACKAGES"]).resolve()
stock = Path(shutil.which(os.getenv("WEAVER", "weaver"))).resolve()
cue = Path(shutil.which(os.getenv("CUE", "cue"))).resolve()
pin = "40f160908195fe8042daeaddfdc6e7e2036aa986"
sha = lambda b: hashlib.sha256(b).hexdigest()
assert sha(stock.read_bytes()) == "480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba"
assert sha(cue.read_bytes()) == "b1e73b13d87ed1812de7626108324600f478b9b862bc926f9a360ffd01d19297"
target = "cue-otel-entity-markdown"
oracle = "docs/markdown"
location = Path("myapp/entities.md")


def bytes_of_tree(path):
    return {p.relative_to(path): p.read_bytes() for p in path.rglob("*") if p.is_file()}


def snapshot(path):
    return {p.relative_to(path): (p.lstat().st_ino, p.lstat().st_mode, p.lstat().st_mtime_ns,
        p.read_bytes() if p.is_file() else None) for p in path.rglob("*")}


with tempfile.TemporaryDirectory(prefix="weaver-entity-directory-") as temporary:
    root = Path(temporary)
    env = os.environ | dict(HOME=temporary, CUE_REGISTRY="none",
        CUE_CACHE_DIR=str(root / "cache"), GOMAXPROCS="2", GOMEMLIMIT="500MiB")
    archive = subprocess.check_output(["git", "-C", packages, "archive", pin, "templates/docs/markdown"], timeout=25)
    with tarfile.open(fileobj=io.BytesIO(archive)) as scope:
        scope.extractall(root, filter="data")
    fixture = root / "templates/docs/markdown/tests/entities"
    source = fixture / "registry"
    source_before = bytes_of_tree(source)

    def run(*args, cwd=root):
        return subprocess.run(args, cwd=cwd, env=env, capture_output=True, timeout=40, check=False)

    def ok(*args):
        observed = run(*args)
        assert observed.returncode == 0, observed
        return observed

    def registry(binary, *args, cwd=root):
        return run(binary, "--quiet", "registry", *args, "--diagnostic-format", "json", cwd=cwd)

    stock_opts = ("--v2", "-r", source, "--params", fixture / "params.yaml", "--templates", root / "templates")
    stock_pages = root / "stock"
    result = registry(stock, "generate", *stock_opts, "--skip-policies", oracle, stock_pages)
    assert result.returncode == 0 and bytes_of_tree(stock_pages) == bytes_of_tree(fixture / "expected"), result
    stock_page = (stock_pages / location).read_bytes()
    assert len(stock_page) == 4405 and sha(stock_page) == "bb010d392eee46324ec85427e3f2e185f7cba7e1e765973b671fc796830e03b4"

    # Reuse the locked literal stock marker clauses. Write a separate corpus
    # of plain Markdown files around them, not a normalized registry source.
    initial = root / "initial"
    initial.mkdir()
    names = ("myapp.service", "myapp.legacy.service", "myapp.worker")
    for key in names:
        (initial / f"{key}.md").write_text(
            f'Prefix.\n\n<!-- weaver .registry.entities[] | select(.type == "{key}") -->\n'
            "old body\n<!-- endweaver -->\n\nSuffix.\n"
        )
    stock_docs = root / "stock-docs"
    shutil.copytree(initial, stock_docs)
    result = registry(stock, "update-markdown", *stock_opts, "--target", oracle, stock_docs)
    assert result.returncode == 0, result
    docs_want = bytes_of_tree(stock_docs)
    assert set(docs_want) == {Path(f"{key}.md") for key in names}

    # Use the untouched stock YAML directly as CUE authoring data. No older
    # admission copy drops identity requirement fields or any source rows.
    cn = repo / "cue-native"
    imported = root / "imported.json"
    imported.write_bytes(ok(cue, "export", cn/"registry.cue", cn/"import-v2.cue",
                            source/"model.yaml", "-l", "source:", "-e", "registry").stdout)
    snapshot_cue = root / "snapshot.cue"
    ok(cue, "import", "-p", "registry", "-l", "registry:", imported, "-o", snapshot_cue)
    renderer = [cn / f for f in ("registry.cue", "materialized.cue", "metric-markdown.cue",
        "registry-markdown.cue", "markdown-links.cue", "otel-span-markdown.cue", "otel-entity-markdown.cue")]
    actual = json.loads(ok(cue, "export", *renderer, snapshot_cue, "-e", "otelEntityPages").stdout)
    assert set(actual) == {"myapp"} and actual["myapp"].encode() == stock_page
    snippets = json.loads(ok(cue, "export", *renderer, cn/"otel-entity-snippets.cue",
                             snapshot_cue, "-e", "otelEntitySnippets").stdout)
    assert set(snippets) == set(names)
    for key in names:
        p = Path(f"{key}.md")
        rendered = (initial / p).read_bytes().replace(b"old body\n", snippets[key].encode())
        assert rendered == docs_want[p], key
    assert bytes_of_tree(source) == source_before
    print("Untouched V2 YAML: exact 4405-byte entity namespace page and three stock literal snippets.")

    for label, variable, direct in [
        ("previous public CUE renderer", "WEAVER_ENTITY_FILE_CLI", False),
        ("target direct YAML ingress", "WEAVER_ENTITY_DIRECTORY_CLI", True),
    ]:
        if not os.getenv(variable):
            continue
        binary = Path(os.environ[variable]).resolve(strict=True)
        args = ("-r", source) if direct else ("--cue-file", snapshot_cue)
        native = root / ("direct" if direct else "file")
        native.mkdir()
        pages = native / "pages"
        docs = native / "docs"
        shutil.copytree(initial, docs)
        generation = ("generate", "--v2", *args, "--skip-policies", target, pages)
        update = ("update-markdown", "--v2", *args, "--target", target, docs)
        rendered = registry(binary, *generation)
        assert rendered.returncode == 0 and bytes_of_tree(pages) == {location: stock_page}, rendered
        earlier = snapshot(native)
        retry = registry(binary, *generation)
        assert retry.returncode != 0 and snapshot(native) == earlier, retry
        stale = registry(binary, *update, "--dry-run")
        assert stale.returncode != 0 and snapshot(native) == earlier, stale
        rendered = registry(binary, *update)
        assert rendered.returncode == 0 and bytes_of_tree(docs) == docs_want, rendered
        earlier = snapshot(native)
        fresh = registry(binary, *update, "--dry-run")
        same = registry(binary, *update)
        assert fresh.returncode == 0 and same.returncode == 0 and snapshot(native) == earlier, (fresh,same)
        if direct:
            assert b"UnstableFileFormat" in stale.stderr, stale
            for suffix, file, contents in [
                ("late-source", "z-invalid.yaml", "file_format: definition/2\nmetrics: [\n"),
                ("policy", "registry-policy.cue", "package registry\npackagePolicy: {}\n"),
            ]:
                bad = root / suffix
                shutil.copytree(source,bad)
                (bad / file).write_text(contents)
                forbidden = native / "never"
                denied = registry(binary, "generate", "--v2", "-r", bad, "--skip-policies", target, forbidden)
                assert denied.returncode != 0 and file.encode() in denied.stderr, denied
                denied = registry(binary, "update-markdown", "--v2", "-r", bad, "--target", target, docs)
                assert denied.returncode != 0 and file.encode() in denied.stderr and snapshot(native) == earlier, denied
            # Malformed selector comes after valid edits by walk order.
            shutil.rmtree(docs)
            shutil.copytree(initial, docs)
            (docs/"z-unsupported.md").write_text("<!-- weaver .registry.entities[] -->\nold body\n<!-- endweaver -->\n")
            earlier = snapshot(native)
            denied = registry(binary, *update)
            assert denied.returncode != 0 and b"z-unsupported.md" in denied.stderr and snapshot(native) == earlier, denied
            layered = root / "override"
            layered.mkdir()
            (layered/".weaver.toml").write_text('[template]\njq_modules = ["not-run.jq"]\n')
            denied = registry(binary, "generate", "--v2", "-r", source, "--skip-policies", target,
                              native/"never", cwd=layered)
            assert denied.returncode != 0 and b"do not accept Jinja templates" in denied.stderr and snapshot(native) == earlier, denied
        print(f"{label}: actual byte parity, stale/fresh dry run and no clobber.")
