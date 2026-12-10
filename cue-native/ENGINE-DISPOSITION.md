# Runtime engine disposition matrix

Run the actual stock and compiled profile executables against the same
authored workflows; do not infer runtime behavior from Cargo edges:

```sh
cue-native/qualify-engine-disposition.py \
  --stock "$WEAVER" --default "$DEFAULT_WEAVER" --no-jq "$NO_JQ_WEAVER" \
  --no-jinja-no-jq "$NO_JINJA_WITH_REGO_WEAVER" --engine-free "$ENGINE_FREE_WEAVER" \
  --require-retirement engine-disposition.json
```

Exit **3** means this bounded matrix verified the existing blocking
boundaries, not that retirement is ready. Any unexpected observation is a
failure and does not write a successful receipt. The matrix records separately:
authored Jinja with an identity selection, Jinja with a non-identity jaq
selection, and an external Rego policy denying publication. Outputs must
match or be refused without creating/replacing artifacts. The scoped native
stats and CUE policy examples show real alternatives; they are not substitutes
for arbitrary templates, queries, or policies. The stock-only scenario only
checks that the original workflows actually exercise the pinned executable;
it does not qualify any compiled profile or claim migration parity.
