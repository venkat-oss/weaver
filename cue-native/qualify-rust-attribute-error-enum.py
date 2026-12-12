#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Pinned stock oracle and optional built verification for exactly error.rs."""
from io import BytesIO
from pathlib import Path
import hashlib
import json
import os
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile

repo = Path(sys.argv[1]).resolve()
contract = Path(__file__).resolve().parent / "rust-attribute-error-namespace.cue"
cue = Path(shutil.which(os.environ.get("CUE", "cue"))).resolve()
stock = Path(shutil.which(os.environ.get("WEAVER", "weaver"))).resolve()
sha = lambda b: hashlib.sha256(b).hexdigest()
assert sha(stock.read_bytes()) == "480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba"
assert sha(cue.read_bytes()) == "b1e73b13d87ed1812de7626108324600f478b9b862bc926f9a360ffd01d19297"
upstream = "6a5ce735150a86a37f10a0bcb8d96eff82cfed7b"
suite = "crates/weaver_codegen_test"
template = f"{suite}/templates/registry"
source = f"{suite}/semconv_registry/registry/error.yaml"
raw = subprocess.check_output(["git", "-C", repo, "archive", upstream, template, source])
artifact = Path("attributes/error.rs")


with tempfile.TemporaryDirectory(prefix="rust-error-enum-") as temporary:
    root = Path(temporary)
    with tarfile.open(fileobj=BytesIO(raw)) as tar:
        tar.extractall(root, filter="data")
    env = os.environ | dict(CUE=str(cue), CUE_REGISTRY="none", CUE_CACHE_DIR=str(root / "cache"),
                           HOME=temporary, GOMAXPROCS="2", GOMEMLIMIT="300MiB")
    out = root / "effects"
    out.mkdir(mode=0o700)
    original = (root / source).read_text()
    subject = root / "model"
    subject.mkdir()
    input_yaml = subject / "error.yaml"

    def run(*args, cwd=root):
        return subprocess.run(args, cwd=cwd, env=env, timeout=30, capture_output=True, check=False)

    def stage(name, authoring, *, witness=True):
        input_yaml.write_text(authoring)
        cmd = [repo / "cue-native/import-mixed.sh"]
        if witness:
            cmd.append("--with-sources")
        imported = run(*cmd, input_yaml)
        assert imported.returncode == 0, imported
        model = root / f"{name}.cue"
        model.write_bytes(imported.stdout)
        return model

    stock_args = (stock, "--quiet", "registry", "generate", "--skip-policies", "-r", subject,
                  "--templates", root / template, "-D", "metrics=false", "rust", root / "stock-out")
    def stock_tree():
        rendered = run(*stock_args)
        assert rendered.returncode == 0 and not rendered.stdout, rendered
        d = root / "stock-out"
        result = {p.relative_to(d): p.read_bytes() for p in d.rglob("*") if p.is_file()}
        shutil.rmtree(d)
        return result

    def typed(model):
        args = (repo / "cue-native/registry.cue", contract, model)
        vetted = run(cue, "vet", "-c", *args)
        if vetted.returncode:
            return vetted
        return run(cue, "export", *args, "-e", "rustAttributeNamespacePlan")

    def decide(name, content):
        model = stage(name, content)
        legacy = stock_tree()
        result = typed(model)
        assert result.returncode == 0 and not result.stderr, result
        plan = json.loads(result.stdout)
        assert plan["version"] == "weaver.generator.rust-attribute-namespace/v1"
        f, = plan["files"]
        assert set(f) == {"path", "contents"} and f["path"] == artifact.as_posix()
        ours = f["contents"].encode()
        assert ours == legacy[artifact] and ours.endswith(b"}\n\n")
        print(json.dumps(dict(stockErrorCase=name, fullBytes=len(ours), sha256=sha(ours))))
        return model, legacy

    base, base_stock = decide("authentic", original)
    assert sha(base_stock[artifact]) == "a59073239093e7c477f246b2df8bd2ba2196dd4050894acf7f4127295adf5662"
    derived_src = original.replace('value: "_OTHER"', 'value: "_CUSTOMMARKER"')
    assert derived_src != original
    derived, derived_stock = decide("derived-enum-value", derived_src)
    assert b'ErrorType::Other => "_CUSTOMMARKER"' in derived_stock[artifact]

    def refuse(name, model):
        r = typed(model)
        assert r.returncode != 0 and not r.stdout and r.stderr, (name,r)
        print(f"{name}: refused before a CUE plan")

    heading = stage("unsupported-heading", original.replace("And something more.", "## More."))
    assert b"## More" in stock_tree()[artifact]
    refuse("stock-positive heading", heading)
    layout_controls = []
    for case, note, allowed_stock in [
        ("unseparated-list", "And one extra item.\n          * Something more.",
         b"/// And one extra item.\n///\n/// - Something more"),
        ("unseparated-list-tail", "And one extra item.\n\n          * This is a bullet.\n          More follows.",
         b"/// - This is a bullet.\n///   More follows"),
        ("consecutive-empty-lines", "And one extra item.\n\n\n          More follows.",
         b"/// And one extra item.\n///\n/// More follows"),
        ("underscore-emphasis", "And something _more_ stays here.",
         b"/// And something *more* stays here"),
    ]:
        model = stage(case, original.replace("And something more.", note))
        assert allowed_stock in stock_tree()[artifact], case
        refuse(f"stock-positive {case}", model)
        layout_controls.append(model)

    incomplete = stage("missing-witness", original, witness=False)
    refuse("missing authored source", incomplete)
    left, right = base.read_text().split("mixedInputSources:", 1)
    split = root / "forged-member.cue"
    assert '_OTHER' in right
    split.write_text(left + "mixedInputSources:" + right.replace("_OTHER", "_FORGED", 1))
    refuse("forged retained enum value", split)

    # Same stock invocation, same paths and index, but the effective project
    # module overrides the enum member independently of the declared source.
    input_yaml.write_text(original)
    assert stock_tree() == base_stock
    (root / "enum-override.jq").write_text(
        'def semconv_grouped_attributes($options): semconv_attributes($options)'
        ' | map(.type.members[0].value = "_OVERRIDDEN")'
        ' | semconv_group_attributes_by_root_namespace;\n'
    )
    config = root / ".weaver.toml"
    config.write_text('[template]\njq_modules = ["enum-override.jq"]\n')
    changed = stock_tree()
    assert set(changed)==set(base_stock) and changed[Path("attributes/mod.rs")]==base_stock[Path("attributes/mod.rs")]
    assert b'ErrorType::Other => "_OVERRIDDEN"' in changed[artifact] and changed[artifact] != base_stock[artifact]
    print(json.dumps(dict(stockEffectiveEnumOverride=sha(changed[artifact]), samePaths=True, indexUnchanged=True)))

    wanted = os.getenv("WEAVER_NAMESPACE_CLI")
    if wanted:
        candidate = Path(shutil.which(wanted)).resolve()
        clean = root / "clean"
        clean.mkdir()
        saved = root / "effective"
        saved.mkdir()
        config.rename(saved / config.name)
        (root / "enum-override.jq").rename(saved / "enum-override.jq")

        def invoke(model, dest, ns="error", cwd=clean):
            return run(candidate, "--quiet", "registry", "generate", "--v2", "--skip-policies",
                       "--cue-file", model, "-D", f"namespace={ns}",
                       "cue-local-rust-attribute-namespace", dest, cwd=cwd)

        def snapshot():
            return {p.relative_to(out): (p.lstat().st_ino, p.lstat().st_mode,
                p.read_bytes() if p.is_file() else None) for p in out.rglob("*")}

        for tag, model, legacy in [("base", base, base_stock), ("derived", derived, derived_stock)]:
            destination = out / tag
            if sys.platform != "linux":
                r = invoke(model, destination)
                assert r.returncode != 0 and not r.stdout and not destination.exists(), r
                continue
            r = invoke(model, destination)
            assert r.returncode == 0 and not (r.stdout or r.stderr), r
            assert {p.relative_to(destination) for p in destination.rglob("*")} == {artifact.parent, artifact}
            assert stat.S_IMODE(destination.stat().st_mode) == 0o700
            assert (destination / artifact).read_bytes() == legacy[artifact]

        if sys.platform == "linux":
            before = snapshot()
            controls = [(heading, out/"never", "error", clean, b"Diagnostic report"),
                        (incomplete, out/"never", "error", clean, b"Diagnostic report"),
                        (split, out/"never", "error", clean, b"Diagnostic report"),
                        (base, out/"never", "client", clean, b"Diagnostic report"),
                        (base, out/"base", "error", clean, b"output already exists"),
                        (base, out/"never", "error", saved, b"does not accept project config"),
                        (base, out/"base", "error", saved, b"does not accept project config")]
            controls.extend((p, out/"never", "error", clean, b"Diagnostic report")
                            for p in layout_controls)
            for model, dst, ns, cwd, marker in controls:
                r = invoke(model, dst, ns, cwd)
                assert r.returncode != 0 and not r.stdout and marker in r.stderr, r
                assert snapshot() == before
            print("Compiled error namespace byte parity and effect-free refusals passed.")
