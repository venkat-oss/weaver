# Runtime engine disposition matrix

## Select compatibility explicitly

Cargo defaults remain unchanged. The `legacy-compat` feature names the
MiniJinja, jaq, and Rego compatibility set without depending on the default
feature list. It does not select a crypto backend. For a host build with
Ring, use:

```sh
cargo build --locked --offline --bin weaver \
  --no-default-features --features crypto-ring,legacy-compat
```

An engine-free host build instead uses only `crypto-ring` with default
features disabled. Neither build command qualifies an installer or a Docker
image. Engine selection and the availability of the CUE executable on
`PATH` are separate concerns.

`qualify-engine-reachability.py` asserts that the currently enabled default
and explicit compatibility builds reach the same locked normal/build CLI
package tree; it records the full tree digest for each profile. That is
graph evidence, not evidence that a given binary was built with those flags.
To qualify actual compatibility behavior, save the artifact from the
explicit build separately and add `--legacy-compat PATH` to the runtime
matrix below. It may be byte-identical to the default build. The runner
checks a separate file and rejects bytes matching a restricted profile,
but does not attest how the binary was built.

## Runtime observations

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

A separate real baseline comparison now has a documented replacement:
[Native stable metric binding comparison](STABLE-METRIC-BINDING-COMPARISON.md)
mirrors Weaver's upstream custom Rego example rather than the synthetic
publication freeze in this matrix. It does not affect the no-Regorus
refusal of arbitrary Rego files.
