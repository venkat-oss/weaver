#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
repo=${1:-$(dirname -- "$0")/..}
proof=$(cd -- "$(dirname -- "$0")" && pwd)
cd -- "$repo"
cue=$(command -v "${CUE:-cue}")
stock=$(command -v "${WEAVER:-weaver}")
test "$(sha256sum "$stock" | cut -d' ' -f1)" = 480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba
test "$(sha256sum "$cue" | cut -d' ' -f1)" = b1e73b13d87ed1812de7626108324600f478b9b862bc926f9a360ffd01d19297
t=$(mktemp -d)
trap 'rm -rf -- "$t"' EXIT
export HOME="$t" CUE_REGISTRY=none CUE_CACHE_DIR="$t/cache" GOMAXPROCS=2 GOMEMLIMIT=300MiB
export CUE="$cue"
upstream=6a5ce735150a86a37f10a0bcb8d96eff82cfed7b
suite=crates/weaver_codegen_test
template_root="$suite/templates/registry"
sources="$suite/semconv_registry/registry"
git archive "$upstream" "$template_root" "$sources/client.yaml" "$sources/error.yaml" "$sources/server.yaml" | tar -xf - -C "$t"
mkdir "$t/authentic" "$t/controls"
for r in client error server; do
    cp "$t/$sources/$r.yaml" "$t/authentic/$r.yaml"
    cp "$t/$sources/$r.yaml" "$t/controls/$r.yaml"
done
cp "$proof/testdata/rust-attribute-index/control.yaml" "$t/controls"
test "$(sha256sum "$t/$template_root/rust/attributes/mod.rs.j2" | cut -d' ' -f1)" = 0e0b86f0adf83fb150b139f69d869d321c228e0731cad132606f11440a71ee99

native_probe() {
  local input=$1
  "$cue" vet -c cue-native/registry.cue "$input" "$proof/rust-attribute-index.cue" || return
  "$cue" export cue-native/registry.cue "$input" "$proof/rust-attribute-index.cue" -e rustAttributeIndexPlan
}
compare() {
  local tag=$1 hash=$2
  shift 2
  (cd "$t"; "$stock" --quiet registry generate --skip-policies -r "$t/$tag" \
      --templates "$t/$template_root" -D metrics=false rust "$t/stock-$tag")
  cue-native/import-mixed.sh --with-sources "$@" >"$t/$tag.cue"
  native_probe "$t/$tag.cue" | python3 -c '
import json, sys
plan = json.load(sys.stdin)
assert plan["version"] == "weaver.generator.rust-attribute-index/v1"
(file,) = plan["files"]
assert file["path"] == "attributes/mod.rs"
sys.stdout.buffer.write(file["contents"].encode("utf-8"))
' >"$t/native-$tag.rs"
  cmp "$t/native-$tag.rs" "$t/stock-$tag/attributes/mod.rs"
  test "$(sha256sum "$t/native-$tag.rs" | cut -d' ' -f1)" = "$hash"
  printf '%s-byte %s %s\n' "$(wc -c <"$t/native-$tag.rs")" "$hash" "$tag"
}
compare authentic ab9ec96d8368cf4582d89709facad3588ae0b12e9e013d214e918fa513d730bc \
    "$t/authentic/"{client,error,server}.yaml
compare controls 9886654512d26331776081e1d5a2605e5d81fb50bb7174fc01bf86993e4839a3 \
    "$t/controls/"{server,control,client,error}.yaml
grep -Fq '//! pub mod other;' "$t/native-controls.rs"
grep -Fq '//! pub mod accepted;' "$t/native-controls.rs"
! grep -Eq 'pub mod (hidden|obsolete);' "$t/native-controls.rs"

refuse() {
    local tag=$1
    if native_probe "$t/$tag.cue" >"$t/refused.$tag" 2>"$t/refused.$tag.err"; then
        echo "unexpected $tag admission" >&2
        return 1
    fi
    test ! -s "$t/refused.$tag"
    printf 'refused without plan: %s\n' "$tag"
}
cue-native/import-mixed.sh "$t/authentic/"{client,error,server}.yaml >"$t/no-source.cue"
refuse no-source
sed 's/id: registry.client/id: outside.client\n    stability: stable/' "$t/authentic/client.yaml" >"$t/foreign.yaml"
cue-native/import-mixed.sh --with-sources "$t/foreign.yaml" >"$t/foreign-group.cue"
refuse foreign-group
sed 's/accepted.only/http2.only/' "$t/controls/control.yaml" >"$t/digit-namespace.yaml"
cue-native/import-mixed.sh --with-sources "$t/digit-namespace.yaml" >"$t/unsafe-case-transform.cue"
refuse unsafe-case-transform
# Remove or hide all previously selected rows, to exercise empty output refusal.
sed '/    attributes:/,$d' "$t/controls/control.yaml" >"$t/empty.yaml"
cat >>"$t/empty.yaml" <<'YAML'
    attributes:
      - id: hidden.only
        type: int
        brief: Hidden by code generation annotation.
        stability: stable
        annotations:
          code_generation:
            exclude: true
YAML
cue-native/import-mixed.sh --with-sources "$t/empty.yaml" >"$t/empty-after-filter.cue"
refuse empty-after-filter
# Keep a valid CUE value but forge an authored key different from the canonical key.
python3 - "$t/authentic.cue" "$t/split-authority.cue" <<'PY'
from pathlib import Path
import sys
left, right = Path(sys.argv[1]).read_text().split('mixedInputSources:', 1)
right = right.replace('id:        "client.address"', 'id:        "rival.address"', 1)
assert '"rival.address"' in right and '"rival.address"' not in left
Path(sys.argv[2]).write_text(left + 'mixedInputSources:' + right)
PY
refuse split-authority
# A binding-valid but false retained filter assertion must not be allowed
# to agree by key while changing the canonical selection.
python3 - "$t/controls.cue" "$t/split-filter.cue" <<'PYTHON'
from pathlib import Path
import re,sys
left, right=Path(sys.argv[1]).read_text().split("mixedInputSources:",1)
right, n = re.subn(r"exclude: +true", "exclude: false", right, count=1)
assert n==1
Path(sys.argv[2]).write_text(left+"mixedInputSources:"+right)
PYTHON
refuse split-filter
printf 'Pinned unmodified upstream Rust attribute index plan parity.\n'
if [ -n "${WEAVER_CODEGEN_CLI:-}" ]; then
    tested=$(realpath "$(command -v "$WEAVER_CODEGEN_CLI")")
    test -x "$tested"
    launch() {
        (cd "$t"; "$tested" --quiet registry generate --v2 --skip-policies \
            --cue-file "$1" cue-local-rust-attribute-index "$2" "${@:3}")
    }
    for tag in authentic controls; do
        launch "$t/$tag.cue" "$t/native-$tag"
        cmp "$t/native-$tag/attributes/mod.rs" "$t/stock-$tag/attributes/mod.rs"
        test "$(find "$t/native-$tag" -type f | wc -l)" -eq 1
        inode=$(stat -c '%i' "$t/native-$tag/attributes/mod.rs")
        if launch "$t/$tag.cue" "$t/native-$tag"; then
            echo "expected no clobber" >&2
            exit 1
        fi
        cmp "$t/native-$tag/attributes/mod.rs" "$t/stock-$tag/attributes/mod.rs"
        test "$(stat -c '%i' "$t/native-$tag/attributes/mod.rs")" = "$inode"
    done
    for tag in no-source foreign-group unsafe-case-transform empty-after-filter split-authority split-filter; do
        if launch "$t/$tag.cue" "$t/no-clobber"; then
            echo "unexpected built $tag admission" >&2
            exit 1
        fi
        test ! -e "$t/no-clobber"
    done
    if launch "$t/authentic.cue" "$t/no-clobber" --templates "$t/$template_root"; then
        echo "unexpected template override" >&2
        exit 1
    fi
    test ! -e "$t/no-clobber"
    test -z "$(find "$t" -maxdepth 1 -name '.weaver-flat-*' -print -quit)"
    printf 'Compiled fixed artifact output, no-clobber, and refusals passed.\n'
fi
