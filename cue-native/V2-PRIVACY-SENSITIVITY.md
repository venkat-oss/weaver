# V2 definition-owned privacy tags

An attribute or enum member in authored V2 YAML can carry the
privacy_sensitivity annotation as a string. The V2 oracle uses representative
PII and PII + PHI tags from Weaver's annotation resolver fixture, measured
against actual stock 0.29.0 packaging. The tag stays metadata: the importer
does not infer sensitivity, impose security policy, or transform values.

An absent tag stays absent. An authored empty string is present and retained.
For enum members, an explicit empty annotations object remains distinct from
omission. Member order, defaulted member IDs, mixed scalar values, and an
integer above the exact float range survive. A metric binding inherits its
definition's tag, including when it supplies an empty annotations patch.
A neighboring code_generation.exclude false is retained independently.

Use-site privacy overrides and other namespaces are intentionally refused.
Stock accepts use-site privacy overrides but re-sorts the additional same-key
catalog variants. The current generic native catalog order is not qualified for
that situation. Scalar annotations on arbitrary signal kinds, general
annotations, and V1 source import are outside this slice. The bounded
attribute-upgrade witness also refuses a definition tag rather than
dropping it from a comparison.

Run test-v2-privacy-sensitivity.sh with stock Weaver 0.29.0 and CUE 0.17.1.
It checks original source presence/order, canonical bound metadata, complete
decoded stock-native package equality, and identical actual stock downstream
readback from both packages. Wrong-typed or out-of-scope tags are rejected.
If WEAVER_PACKAGES is supplied it also compares the complete stock diagnostic
for a tagged enum used as an invalid reference attribute type.
