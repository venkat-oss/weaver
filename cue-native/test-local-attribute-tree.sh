#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
stock=$(command -v "${WEAVER:-weaver}")
test "$(sha256sum "$stock" | cut -d' ' -f1)" = 480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba
export CUE_REGISTRY=none CUE_CACHE_DIR="$tmp/cache"
templates=$PWD/tests/v2_forge/templates
mkdir "$tmp/model"
cp tests/v2_forge/model/test.yaml "$tmp/model"
sed '/^attribute_groups:/,$d' "$tmp/model/test.yaml" >"$tmp/attributes.yaml"
cue export cue-native/registry.cue cue-native/import-v2.cue "$tmp/attributes.yaml" -l source: -e registry >"$tmp/registry.json"
cue import -p registry -l registry: "$tmp/registry.json" -o "$tmp/registry.cue"
cue vet -c cue-native/registry.cue "$tmp/registry.cue"
cue export cue-native/registry.cue "$tmp/registry.cue" cue-native/grouped-attributes.cue -e groupedAttributes >"$tmp/grouped.json"
"$stock" --quiet registry generate markdown "$tmp/stock" --v2 --skip-policies -r "$tmp/model" --templates "$templates"
cp cue-native/local-attribute-tree.cue "$tmp/contract.cue"
cat >"$tmp/generator.cue" <<'CUE'
package generator
import "strings"
generatorOutput: {
  version: "weaver.generator.attribute-tree/v1"
  files: [for ns in generatorInput.namespaces
    if generatorParameters.include_namespace == "" || ns.root_namespace == generatorParameters.include_namespace {
      path: "attributes/\(ns.root_namespace).md"
      contents: "# \(ns.root_namespace) Attributes\n\n\n" +
        strings.Join([for a in ns.attributes {"- `\(a.key)` - \(a.brief)\n"}], "")
  }]
}
CUE
mkdir "$tmp/author"
cp "$tmp/generator.cue" "$tmp/author"
python3 - "$tmp" <<'PY'
import json,pathlib,subprocess,sys
p = pathlib.Path(sys.argv[1])
groups = [{"root_namespace":n["root_namespace"], "attributes":[{k:a[k] for k in ("key","brief")} for a in n["attributes"]]} for n in json.loads((p/"grouped.json").read_text())]
stock = {str(f.relative_to(p/"stock")):f.read_bytes() for f in (p/"stock/attributes").iterdir()}
def probe(groups, params):
    context={"version":"weaver.generator.attribute-namespaces/v1","namespaces":groups}
    (p/"input.cue").write_text(f"package generator\ngeneratorInput: {json.dumps(context)}\ngeneratorParameters: {json.dumps(params)}\n")
    return subprocess.run(["cue","export","contract.cue","generator.cue","input.cue"],cwd=p,capture_output=True,timeout=15)
for suffix in ("", "my"):
    got=probe(groups, {"include_namespace":suffix} if suffix else {})
    assert got.returncode==0,got.stderr
    assert {r["path"]:r["contents"].encode() for r in json.loads(got.stdout)["generatorOutput"]["files"]} == {n:b for n,b in stock.items() if not suffix or n == "attributes/my.md"}
for invalid,params in ((groups+[groups[0]],{}),([dict(groups[0],root_namespace="../bad")],{}),([dict(groups[0],root_namespace="nul")],{}),(groups,{"include_namespace":True}),(groups,{"typo":True})):
    got=probe(invalid,params)
    assert got.returncode != 0 and not got.stdout, got
import concurrent.futures, os, shutil, stat
for profile in ("WEAVER_CLI", "WEAVER_ENGINE_FREE_CLI"):
    if not os.getenv(profile):
        continue
    binary = pathlib.Path(shutil.which(os.environ[profile])).resolve(strict=True)
    out = p / (profile + "-out")
    author = p / "author/generator.cue"
    original = author.read_text()
    def run(out, *flags):
        return subprocess.run([binary, "--quiet", "registry", "generate", "--v2",
                               "--skip-policies", "--cue-file", p/"registry.cue",
                               "--templates", p/"author", *flags,
                               "cue-local-attribute-tree", out], cwd=p, capture_output=True, timeout=25)
    got = run(out)
    if sys.platform != "linux":
        assert got.returncode != 0 and b"Linux atomic no-replace" in got.stderr, got
        assert not out.exists()
        continue
    assert got.returncode == 0 and not (got.stdout or got.stderr), got
    def files(output):
        return {str(f.relative_to(output)):f.read_bytes() for f in output.rglob("*") if f.is_file()}
    assert files(out) == stock
    assert stat.S_IMODE(out.stat().st_mode) == stat.S_IMODE((out/"attributes").stat().st_mode) == 0o700
    inode = (out.stat().st_ino, (out/"attributes").stat().st_ino)
    got = run(out)
    assert got.returncode != 0 and b"already exists" in got.stderr, got
    assert files(out) == stock and inode == (out.stat().st_ino, (out/"attributes").stat().st_ino)
    selected = p / (profile + "-selected")
    got = run(selected, "-D", "include_namespace=my")
    assert got.returncode == 0 and not (got.stdout or got.stderr), got
    assert files(selected) == {"attributes/my.md": stock["attributes/my.md"]}
    denied = p / (profile + "-denied")
    got = run(denied, "-D", "include_namespace=does-not-exist")
    assert got.returncode != 0 and not denied.exists(), got
    for path, args, diagnostic in (
        ("attributes/synthetic.md", (), b"does not match a selected"),
        ("attributes/attr2.md", ("-D", "include_namespace=my"), b"does not match a selected"),
        ("attributes/../escape.md", (), b"invalid value"),
        ("documents/my.md", (), b"invalid value"),
    ):
        import re
        author.write_text(re.sub(r'path: "attributes/[^"]+"', f'path: "{path}"', original))
        got = run(denied, *(args or ("-D", "include_namespace=my")))
        assert got.returncode != 0 and diagnostic in got.stderr and not denied.exists(), got
        assert not (p/"escape.md").exists() and files(out) == stock
    author.write_text(original)
    contenders = p / (profile + "-race")
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as workers:
        won, lost = sorted((f.result() for f in (workers.submit(run, contenders),workers.submit(run, contenders))),
                           key=lambda f: f.returncode)
    assert won.returncode == 0 and lost.returncode != 0 and b"already exists" in lost.stderr, (won,lost)
    assert files(contenders) == stock and not list(p.glob(".weaver-flat-*"))
print("Pinned stock attribute namespace output is byte-exact for two files, then one explicitly selected; invalid and duplicate path or parameter rejected.")
PY
