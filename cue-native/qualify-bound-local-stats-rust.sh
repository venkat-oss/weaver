#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# The <compiled-test-binary> comes from cargo test --bin weaver --no-run.
set -eu
[ "$#" -eq 1 ]
case "$1" in /*) binary=$1 ;; *) binary=$PWD/$1 ;; esac
: "${WEAVER_CUE_ARCHIVE:?absolute path to the pinned Linux amd64 CUE release}"
: "${WEAVER:?absolute path to the pinned stock Weaver release}"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export WEAVER_CUE_POISON_MARKER="$work/canary"
export GOMAXPROCS=2 GOMEMLIMIT=400MiB
cat >"$work/cue" <<'POISON'
#!/bin/sh
printf hit >"$WEAVER_CUE_POISON_MARKER"
exit 72
POISON
chmod +x "$work/cue"
PATH="$work:$PATH" "$binary" --ignored --exact \
  registry::stats::bound_runtime_tests::local_stats_uses_one_immutable_cue_for_every_stage
