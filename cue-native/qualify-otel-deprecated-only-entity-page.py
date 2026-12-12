#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Pinned stock vs CUE local V2 entity generation with no current rows."""
from pathlib import Path
import hashlib
import io
import json
import os
import subprocess
import tarfile
import tempfile

root = Path(__file__).resolve().parents[1] / "cue-native"
stock = Path(os.environ["WEAVER"]).resolve(strict=True)
cue = Path(os.environ["CUE"]).resolve(strict=True)
packages = Path(os.environ["WEAVER_PACKAGES"]).resolve(strict=True)
native = os.environ.get("WEAVER_DEPRECATED_ENTITY_CLI")
sha = lambda b: hashlib.sha256(b).hexdigest()
assert sha(stock.read_bytes()) == "480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba"
assert sha(cue.read_bytes()) == "602b58e9e6573f5b0523dd7584027341ce70c6d397b75cb8b50913f4c008e296"
stock_pin = "40f160908195fe8042daeaddfdc6e7e2036aa986"
contract = tuple(root/p for p in (
    "registry.cue", "materialized.cue", "metric-markdown.cue",
    "registry-markdown.cue", "markdown-links.cue", "otel-span-markdown.cue",
    "otel-entity-markdown.cue"))
location = Path("myapp/entities.md")
page_target = "cue-otel-entity-markdown"


def inventory(path):
    return {
        item.relative_to(path): (item.stat().st_ino, item.stat().st_mode,
            item.stat().st_mtime_ns, item.read_bytes() if item.is_file() else None)
        for item in [path, *path.rglob("*")] if item.exists()
    }


with tempfile.TemporaryDirectory(prefix="weaver-retired-entity-") as tmp:
    here = Path(tmp)
    env = os.environ | dict(HOME=tmp, CUE_REGISTRY="none", CUE_CACHE_DIR=str(here/"cache"),
                            GOMAXPROCS="2", GOMEMLIMIT="500MiB", LC_ALL="C",
                            PATH=str(cue.parent)+os.pathsep+os.environ["PATH"])
    archive = subprocess.check_output(["git", "-C", packages, "archive", stock_pin,
                                       "templates/docs/markdown"], timeout=30)
    with tarfile.open(fileobj=io.BytesIO(archive)) as packed:
        packed.extractall(here, filter="data")

    def run(*args):
        return subprocess.run(args, env=env, cwd=here, capture_output=True, timeout=60)

    def ok(*args):
        done = run(*args)
        assert done.returncode == 0, done
        return done.stdout

    def derive(name, doc):
        source = here/name
        source.mkdir()
        (source/"model.yaml").write_text(doc)
        return source

    def import_model(source):
        model = source.with_suffix(".json")
        model.write_bytes(ok(cue, "export", root/"registry.cue", root/"import-v2.cue",
                             source/"model.yaml", "-l", "source:", "-e", "registry"))
        snapshot = source.with_suffix(".cue")
        ok(cue, "import", "-p", "registry", "-l", "registry:", model, "-o", snapshot)
        return snapshot

    def stock_render(source, destination, params):
        ok(stock, "--quiet", "registry", "generate", "--v2", "-r", source,
           "--params", params, "--templates", here/"templates", "--skip-policies",
           "docs/markdown", destination)

    def native_render(source, out, snapshot=None):
        selector = ("--cue-file", snapshot) if snapshot else ("-r", source)
        return run(native, "--quiet", "registry", "generate", "--v2", *selector,
                   "--diagnostic-format", "json", "--skip-policies", page_target, out)

    fixture = here/"templates/docs/markdown/tests/entities"
    locked = (fixture/"registry/model.yaml").read_text()
    definitions, entities = locked.split("entities:\n")
    worker = "  - type: myapp.worker\n"
    worker_row = worker + entities.split(worker)[1]
    one = definitions + "entities:\n" + worker_row
    two = one + worker_row.replace("myapp.worker", "myapp.old.worker")
    params = fixture/"params.yaml"
    exclude_params = here/"exclude.yaml"
    exclude_params.write_text(params.read_text().replace("exclude_deprecated: false", "exclude_deprecated: true"))

    uncategorized = one.replace("reason: obsoleted", "reason: uncategorized", 1)
    for case, authoring in (("only-obsoleted", one), ("two-obsoleted", two),
                            ("only-uncategorized", uncategorized)):
        src = derive(case, authoring)
        unchanged = inventory(src)
        dest = here/(case+"-stock")
        stock_render(src, dest, params)
        assert [p.relative_to(dest) for p in dest.rglob("entities.md")] == [location]
        raw = (dest/location).read_bytes()
        assert b"| Type | Stability | Description |\n| --- | --- | --- |\n\n## Deprecated\n" in raw
        assert b"### `myapp.worker`" in raw
        if case == "only-obsoleted":
            assert sha(raw) == "9865545bec97704e79e4c1a2b653d47c90021f67e67112ca31a370b7e8a84aa0"
        elif case == "two-obsoleted":
            assert b"### `myapp.old.worker`" in raw
        else:
            prior = (here/"only-obsoleted-stock"/location).read_bytes()
            assert raw == prior.replace(b"**Obsoleted:**", b"**Uncategorized:**")
            assert sha(raw) == "7ba45e775ce5e42364ffbf5c9b3e874fc23663fb12a7ceaa007a3378feba62cb"
        snapshot = import_model(src)
        ok(cue, "vet", "-c", root/"registry.cue", snapshot)
        actual = json.loads(ok(cue, "export", *contract, snapshot, "-e", "otelEntityPages"))
        assert set(actual) == {"myapp"} and actual["myapp"].encode() == raw, case
        print(f"{case}: stock/native CUE exact {len(raw)} bytes, sha256={sha(raw)}")
        if native:
            for mode, model in (("direct-yaml", None), ("cue-file", snapshot)):
                out = here/(case+"-"+mode)
                result = native_render(src, out, model)
                assert result.returncode == 0, result
                assert {p.relative_to(out) for p in out.rglob("*") if p.is_file()} == {location}
                assert (out/location).read_bytes() == raw
                saved = inventory(out)
                assert native_render(src, out, model).returncode != 0 and inventory(out) == saved
                existing = here/(case+"-"+mode+"-file")
                existing.write_bytes(b"never overwritten\n")
                saved = inventory(existing)
                assert native_render(src, existing, model).returncode != 0 and inventory(existing) == saved
                print(f"{case} {mode}: compiled stock parity and no-clobber")
        assert inventory(src) == unchanged
    # Combined publication still drops deprecated-only namespaces when asked;
    # this admission only expands the standalone default-including projection.
    stock_excluded = here/"excluded-stock"
    stock_render(src, stock_excluded, exclude_params)
    assert not list(stock_excluded.rglob("entities.md"))
    collision = derive("collision", one + one.split("entities:\n")[1].replace("myapp.worker", "myapp.work.er"))
    snapshot = import_model(collision)
    ok(cue, "vet", "-c", root/"registry.cue", snapshot)
    denied = run(cue, "export", *contract, snapshot, "-e", "otelEntityPages")
    assert denied.returncode != 0 and not denied.stdout and b"unique anchors" in denied.stderr, denied
    if native:
        rejected = here/"never"
        for model in (None, snapshot):
            denied = native_render(collision, rejected, model)
            assert denied.returncode != 0 and not rejected.exists() and b"unique anchors" in denied.stderr, denied
    print("Duplicate deprecated entity headings: refused before any plan or artifact.")

    # Adjacent stock-positive formatting is not admitted until its layout
    # can be represented. Whole canonical vet still accepts the source.
    prose = uncategorized.replace(
        "note: Workers are no longer modeled as a separate entity.",
        'note: "Workers are no longer modeled.\\nUse sessions instead."', 1)
    assert prose != uncategorized
    source = derive("multiline-note", prose)
    other = here/"stock-multiline"
    stock_render(source, other, params)
    assert b"Use sessions instead." in (other/location).read_bytes()
    snapshot = import_model(source)
    ok(cue, "vet", "-c", root/"registry.cue", snapshot)
    denied = run(cue, "export", *contract, snapshot, "-e", "otelEntityPages")
    assert denied.returncode != 0 and not denied.stdout and denied.stderr, denied
    if native:
        for mode, model in (("direct-yaml", None), ("cue-file", snapshot)):
            out = here/("multiline-refused-"+mode)
            occupied = here/("multiline-occupied-"+mode)
            occupied.mkdir()
            (occupied/"diff.md").write_bytes(b"caller owned")
            before = inventory(occupied)
            denied = native_render(source, out, model)
            assert denied.returncode != 0 and not out.exists(), denied
            denied = native_render(source, occupied, model)
            assert denied.returncode != 0 and inventory(occupied) == before, denied
    print("Stock-positive multiline uncategorized note: refused before plan or output.")
