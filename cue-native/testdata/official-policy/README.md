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

Pass `--native /path/to/built-weaver --cue /path/to/cue` to additionally run the
nine mapped cases: seven compatibility cases (two each for events, metrics,
and spans, and one for attributes) and two no-baseline metric naming cases
(brief punctuation and namespace collisions). This lane imports each untouched V2
input through the CUE importer, invokes the native check entry point, and
compares all policy finding payloads. Stock advisory warnings are not part of
the native findings contract; stock and legacy diagnostic envelopes are still
qualified separately. The native comparison checks each lane's exact origin
(`current` or `policy.cue`) before normalizing that one field. Evidence includes
the distinct native binary, CUE executable, and local proof-source digests.

Use `--projection-only` to compare direct CUE findings for the same cases without
representing them as native CLI evidence. Use `--require-native` to return exit 3
while the release gate is incomplete. Nine mapped cases are not general stock
parity or Rego retirement. The two
entity association fixtures have no expected findings; add a nonempty
violation control before claiming that rule family is qualified.

The scoped attribute compatibility rule uses typed local registry facts.
The companion `test-attribute-compatibility-scope.sh` locks unstable attribute
and member deletion, exact int64 contexts, stock deny-set deduplication, and
missing-baseline refusal. It preserves stock's previous value in both value
context fields; the message independently reports the new value.
