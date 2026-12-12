#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
repo=$(realpath "${1:?pass Weaver repository}")
proof=$(cd -- "$(dirname -- "$0")" && pwd)
stock=$(realpath "$(command -v "${WEAVER:-weaver}")")
cue=$(realpath "$(command -v "${CUE:-cue}")")
test "$(sha256sum "$stock" | cut -d' ' -f1)" = 480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba
test "$(sha256sum "$cue" | cut -d' ' -f1)" = b1e73b13d87ed1812de7626108324600f478b9b862bc926f9a360ffd01d19297
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT
export CUE="$cue" CUE_REGISTRY=none CUE_CACHE_DIR="$t/cache" HOME="$t" GOMAXPROCS=2 GOMEMLIMIT=300MiB
upstream=6a5ce735150a86a37f10a0bcb8d96eff82cfed7b
suite=crates/weaver_codegen_test
source="$suite/semconv_registry/registry"
templates="$suite/templates/registry"
git -C "$repo" archive "$upstream" "$templates" "$source/client.yaml" "$source/server.yaml" "$source/error.yaml" | tar -xf - -C "$t"
model="$repo/cue-native/registry.cue"
contract="$proof/rust-attribute-namespace.cue"
stock_render() {
    local ns=$1
    mkdir "$t/$ns"
    cp "$t/$source/$ns.yaml" "$t/$ns/"
    (cd "$t"; "$stock" --quiet registry generate --skip-policies -r "$t/$ns" \
      --templates "$t/$templates" -D metrics=false rust "$t/stock-$ns")
}
plan() {
    local ns=$1 input=$2
    printf 'package registry\nrustAttributeNamespace: "%s"\n' "$ns" >"$t/selector.cue"
    "$cue" vet -c "$model" "$contract" "$input" "$t/selector.cue" || return
    "$cue" export "$model" "$contract" "$input" "$t/selector.cue" -e rustAttributeNamespacePlan
}
for ns in client server error; do
    stock_render "$ns"
    "$repo/cue-native/import-mixed.sh" --with-sources "$t/$ns/$ns.yaml" >"$t/$ns.cue"
done
for ns in client server; do
    plan "$ns" "$t/$ns.cue" >"$t/$ns.json"
    python3 - "$t/$ns.json" "$t/stock-$ns/attributes/$ns.rs" "$ns" <<'PY'
import hashlib,json,sys
from pathlib import Path
path,stock,namespace=sys.argv[1:]
p=json.loads(Path(path).read_bytes())
assert p['version']=='weaver.generator.rust-attribute-namespace/v1'
f,=p['files']
assert set(f)=={'path','contents'} and f['path']==f'attributes/{namespace}.rs'
artifact=f['contents'].encode()
assert artifact.endswith(b';\n\n') and artifact==Path(stock).read_bytes()
print(f'{f["path"]}: {len(artifact)} stock-identical bytes, {hashlib.sha256(artifact).hexdigest()}')
PY
done
refuse() {
    local n=$1 ns=$2 input=$3
    if plan "$ns" "$input" >"$t/no-plan" 2>"$t/refusal"; then
        echo "unexpected admission: $n" >&2
        return 1
    fi
    test -s "$t/refusal"
    test ! -s "$t/no-plan"
    printf '%s: refused without a plan or artifact\n' "$n"
}
test -s "$t/stock-error/attributes/error.rs"
refuse stock-positive-enum error "$t/error.cue"
refuse selection-mismatch server "$t/client.cue"
"$repo/cue-native/import-mixed.sh" "$t/client/client.yaml" >"$t/current-only.cue"
refuse omitted-source-witness client "$t/current-only.cue"
python3 - "$t/client.cue" "$t/split-witness.cue" <<'PY'
import sys
from pathlib import Path
left,right=Path(sys.argv[1]).read_text().split('mixedInputSources:',1)
assert '10.1.2.80' in right
Path(sys.argv[2]).write_text(left+'mixedInputSources:'+right.replace('10.1.2.80','10.1.2.81',1))
PY
refuse split-authored-example client "$t/split-witness.cue"
test ! -e "$t/attributes"

if [ -n "${WEAVER_NAMESPACE_CLI:-}" ]; then
    tested=$(realpath "$(command -v "$WEAVER_NAMESPACE_CLI")")
    python3 "$proof/qualify-rust-attribute-namespace-host.py" "$tested" "$t" "$t/$templates"
fi
