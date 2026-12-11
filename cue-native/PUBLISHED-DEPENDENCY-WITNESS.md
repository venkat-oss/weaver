# Published dependency witness

A published `resolved/2.0` artifact records which exact package provided a
symbol when it was built. Its manifest describes the authored direct edges.
Those are separate claims: a published package can retain wire attribution
to a dependency absent from its manifest. Do not synthesize an authored edge
from a wire dependency list or use historical attribution to choose a current
version.

```sh
cue export cue-native/registry.cue cue-native/staged-dependency-graph.cue \
  cue-native/staged-dependency-payload.cue \
  cue-native/published-dependency-witness.cue witness.cue \
  -e publishedDependencyWitness
```

Supply `publishedDependencyWitnessInput` with an exact-URL keyed `packages`
map and a list `symbols` of `{container, key: {kind, namespace: "base", id}}`
requests. Each package has an `authored` header (schema URL and direct
dependency URLs decoded from the manifest) and its complete resolved
`wire`. Supply the defining package independently, under its exact historical
URL. The content comparison is not an attestation of where the caller fetched
these bytes.

The output reports authored direct edges and the observed wire closure in
physical order. For each requested re-exported base metric/span, the
projection reads the wire source index in the actual container, checks that
the matching row in the independently provided owner is local and unique,
and proves exact canonical payload, ordered bindings, and wire requirement
presence. It reports the historical owner and whether that exact owner also
appeared directly in the manifest. A different release, another relay, or a
forged row does not replace missing/invalid independent evidence.

The pristine published diamond reports that A observed C v1.1 while A
declared no direct edge; pinned Weaver selects C v1.2 at the root. This
projection reports no current selection, and the existing staged resolver
still refuses that graph. The witness does not recursively validate every
closure entry, resolve the current graph, or act as a package loader. It uses
the staged payload reader's signal-owned public bindings scope.
