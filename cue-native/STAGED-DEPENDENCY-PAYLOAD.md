# Staged dependency payload readback

The staged graph already preserves authored direct edges, original package
closure, selected version closure and exact package URLs. The separate
`staged-dependency-payload.cue` projection uses that graph and exact requested
base metric/span IDs to read **complete, independently obtained resolved wire
documents**, keyed by exact URL. This is a readback surface, not a new
declarative registry or a production CLI loader.

Evaluate with:

```sh
cue export cue-native/registry.cue cue-native/staged-dependency-graph.cue \
  cue-native/staged-dependency-payload.cue staged.cue -e stagedDependencyPayload
```

In addition to `stagedDependencyGraphInput`, supply:

- `stagedDependencyWire`: the complete decoded `resolved/2.0` document for each
  exact package URL in the **original** closure. A missing or extra witness,
  different URL, or different physical dependency order rejects. A relay cannot
  supply an owner's independently witnessed package.
- `stagedDependencySymbols`: a list of exact `{kind, namespace: "base", id}`
  requests. This lane admits base metric/span only. It does not choose wildcard
  or refinement policies.

The projection obtains offers from the root's direct packages, retaining their
authored order through `#BindDependencySymbol`. It compares the offered payload,
ordered bindings and explicit-vs-absent wire requirement to the original
defining package, resolving physical source/base indexes against the **container
of each index**. Multiple observed offers must agree on a single exact original
owner and payload; distinct rival owners are refused. After selecting the graph
winner, it **reads the complete same-ID local export from that selected owner**
and all its bound attributes. No fieldwise merge or old-version fallback occurs.
The output is a graph witness and ordered `{binding, payload}` list, with each
payload conforming to `#ResolvedMetric` or `#ResolvedSpan` and concrete bound
attribute provenance. The span's owner is in its binding; the existing
canonical span shape has no separate provenance field. A missing signal
requirement materializes the canonical recommendation; there is no wire
re-export claim from this projection.

This lane requires signal-owned public base bindings and does not admit
cross-owner attribute bindings, links, associations, or unresolved templates.
A staged re-export with different inherited metadata, invalid physical indexes,
or unwitnessed original explicit requirements fails before output. Older
manifest/2.0 artifacts whose transitive claims lack independently witnessed
direct edges remain unsupported. These boundaries are explicit rather than
silently treating incomplete evidence as an empty graph or ignored payload.

## Local CLI readback

`weaver registry verify-dependencies --request request.json` reads local artifacts
and prints the verified staged payload as JSON. This is opt-in and does not
change `registry package`, follow manifest URIs, or fetch missing artifacts.
The request is JSON:

```json
{
  "root_manifest": "root/manifest.yaml",
  "providers": [
    {"manifest": "base/manifest.yaml", "wire": "base/resolved.yaml"},
    {"manifest": "relay/manifest.yaml", "wire": "relay/resolved.yaml"}
  ],
  "symbols": [{"kind": "metric", "namespace": "base", "id": "base.uptime"}]
}
```

Include a provider pair for every owner in the observed original closure,
even when a newer version wins. Paths are relative to the request directory;
repeated artifact paths, nonregular artifacts, parent traversal and symlinks
along those relative paths are rejected. Manifest authored direct edges and
wire physical closure order are read separately from the actual snapshot
bytes. The request names exact base metrics and spans, not wildcards or
refinement IDs. The adapter writes no package files and prints no JSON on
failure. It verifies graph/payload consistency rather than authenticating the
publisher; the caller is responsible for obtaining trusted artifacts.

## Package an exact direct public attribute group

For a bounded V2 authored definition that imports one exact public attribute
group, use the existing staged selectors package route:

```sh
weaver registry package --v2 --skip-policies \
    --staged-base-selectors-request request.json \
    --resolved-registry-uri resolved.yaml -o ./package
```

The request has `root_manifest`, `root_definition`, and the same
`providers` artifact pairs as above, not a `symbols` list. The root
definition names the group under `imports.attribute_groups`. One unambiguous
direct provider must supply the complete ordered group. A locally authored
attribute of the same name remains local; the group retains its provider's
binding. Group wildcards, group re-exports, mixed selector kinds, and policy
evaluation are outside this route. Invalid or ambiguous input does not write
an output directory, and an existing destination is not overwritten.

## Package exact metrics from two direct leaves

The same explicit command and request shape can publish metrics alone. Supply
two distinct direct providers, each a dependency-free staged manifest and
registry pair. The root V2 definition names exact metrics, not wildcards:

```yaml
file_format: definition/2
imports:
  metrics: [example.counter, example.gauge]
```

No span or event import is needed. Bindings keep their provider identity even
when the two providers use the same attribute key. The root manifest keeps its
authored dependency order. If no metric is visible, an exact name is offered
by two distinct owners, or a provider's manifest and wire data disagree,
Weaver refuses before writing the package. An existing destination is not
overwritten. This path neither discovers upstream registries nor authenticates
them; use independently trusted manifest and registry pairs.
