# CUE-native registry: HTTP histogram slice

Author a metric and reusable attribute definitions directly in CUE, check them,
and emit instrumentation-oriented JSON with the CUE CLI:

```sh
cue vet -c cue-native/registry.cue cue-native/testdata/http/*.cue
cue export cue-native/registry.cue cue-native/testdata/http/*.cue -e output
./cue-native/test.sh
```

Tested with CUE v0.17.1. No Rust build, YAML registry input, Rego, MiniJinja,
or jq is needed to author, validate, and export this slice. The test reads
upstream's checked-in YAML golden solely as an independent compatibility oracle;
the emitted JSON is a named metric projection, not a full `resolved/2.0` package.

The two authoring files unify under a single registry contract. An attribute
reference resolves by key. Notes and examples may be refined at the use site,
with explicit precedence limited to those fields; the base definition is not
changed. A missing reference, a conflicting definition, a wrong example type, an
unknown metric field, or a missing metric fails the check. The test compares
both resolved attributes and the histogram contract with upstream's v2 HTTP
fixture under `crates/weaver_resolver/data/registry-test-v2-1-everything`.

## Migration order

1. **This slice:** CUE input -> contract validation -> local reference resolution
   -> one usable JSON descriptor (histogram, string/int attributes).
2. **Next:** Expand to a named registry consumer and the full v2 resolved format.
   Compare catalogs, requirements, refinements, and dependency behavior against
   upstream fixtures before changing how the existing CLI resolves registries.
3. **Then:** Move one real policy and one artifact generator at a time, verifying
   both output and diagnostics. Remove a legacy dependency only after its last
   supported consumer has migrated or been explicitly retired.

The upstream CLI, other signal kinds, file/archive dependency loading, Rego
policies, report/code templates, and the OTLP receiver are unchanged. The CUE
evaluator does not replace network I/O; keep those concerns separate.
