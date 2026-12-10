# Pinned policy qualification ledger

The 38 IDs name untouched cases from OpenTelemetry Weaver Packages commit
40f160908195fe8042daeaddfdc6e7e2036aa986. They include 36 policy cases (31 deny,
five allow) and two expected resolver rejections that supersede old policy
expectations. All 38 are required even for a stock-only run. The original
fixture tree cannot be edited by the runner.

Run from anywhere with Python 3.12 or newer and an existing local packages
checkout and stock Weaver 0.29.0 executable:

    cue-native/qualify-official-policy.py /path/to/weaver-packages /fresh/evidence \
      --stock /path/to/stock-weaver --current-legacy /path/to/built-weaver

The optional legacy lane requires exact process and raw stream parity; if a
candidate deliberately changes diagnostics, first review and explicitly
record that difference rather than weakening this gate. For fixture comparison
only, the script matches finding payloads as an unordered multiset and
normalizes the upstream empty-context convention. The evidence still contains
the actual ordered diagnostic streams and per-case process outcomes, separate
from result.json, which records digests and the native mapping state. Source
artifact-to-commit attestation is outside this runner; its binary digest is not
a source or feature-profile assertion.

Pass `--native /path/to/built-weaver --cue /path/to/cue` to execute the
native mappings in the ledger. Policy mappings import the untouched V2 input,
invoke the CUE-backed check entry point, and compare the complete finding
payload. The comparison verifies each lane's policy origin before normalizing
it. Stock advisory warnings are preserved separately and are not counted as
policy findings. Two association mappings test the typed resolver and include
a nested negative control. Missing rename targets are also model rejections:
the native lane checks the locked message, with policies skipped, and verifies
that packaging neither creates nor changes the destination.

Use `--projection-only` to examine the direct CUE result without adding
native CLI passes. Use `--require-native` to return exit 3 while the release
gate is incomplete. Passing requires all 38 actual native outcomes, the
same executable in both native and legacy lanes, and
`--require-enum-boundary-evidence`. The duplicate member-ID row uses a
check-only authored CUE projection to match both stock findings from the
original YAML. It does not claim identical resolution stages or raw warning
streams. The same source is still rejected by strict import and canonical
check and package, even with policies skipped, with no new or clobbered
artifacts. That separate proof is required, not a substitute for matching
the findings. The evidence includes native binary, CUE executable, and
proof-source digests. Mapped cases are not a claim of general stock parity
or dependency retirement.

The scoped attribute compatibility rule uses typed local registry facts.
The companion `test-attribute-compatibility-scope.sh` locks unstable attribute
and member deletion, exact int64 contexts, stock deny-set deduplication, and
missing-baseline refusal. It preserves stock's previous value in both value
context fields; the message independently reports the new value.
