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

## Package a local v2 registry

The same CUE input can produce a Weaver publication manifest and resolved
registry. Pass a fresh destination whose parent directory already exists. The
filesystem adapter uses GNU coreutils and stages both files before publishing
the directory. It will not overwrite an existing package.

```sh
./cue-native/package.sh ./http-package cue-native/testdata/http/*.cue \
    cue-native/testdata/package/publication.cue
./cue-native/test-package.sh
```

The output contains `manifest.yaml` and `resolved.yaml`; YAML is the existing
wire format, not the authoring format. CUE generates the catalog indices,
use-site refinements, and publication metadata. The test requires Weaver
0.29.0 to compare both parsed artifacts and to package a downstream registry
that references an attribute from the CUE package. Weaver runs only as an
oracle and consumer in the test, never in the CUE packaging path.

The supported package scope is dependency-free registries with the same
histogram, string/int attribute, and local refinement scope as the descriptor,
plus a versioned publication URL. Other instrument types, signals, remote
dependencies, policy engines, templates, and the upstream CLI are unchanged.
