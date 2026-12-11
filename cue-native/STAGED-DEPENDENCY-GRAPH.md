# Staged dependency graph evidence

`staged-dependency-graph.cue` validates a complete local graph of independently
decoded manifest and resolved package headers before using the ordinary CUE
dependency selector. It does not resolve registry symbols or publish a
package. Semantic payloads belong to the canonical registry and owner-qualified
readers, not to this graph.

Evaluate it with `cue export cue-native/registry.cue
cue-native/staged-dependency-graph.cue headers.cue -e stagedDependencyGraph`.
`headers.cue` supplies `stagedDependencyGraphInput`:

- `root_schema_url` is the exact local root URL and `direct` is its ordered,
  authored list of dependency URLs.
- `packages` is keyed by every exact dependency URL reachable through witnessed
  manifest edges, including superseded versions. It may not include the root
  or disconnected package rows.
- Each row has `manifest` and `wire` objects independently decoded from that
  package's two artifacts. Both carry an explicit `schema_url` that must match
  the row's exact key. Their explicit `dependencies` arrays carry different
  facts: ordered direct edges in `manifest`, selected transitive URLs in `wire`.
  An adapter may decode an omitted dependencies list as empty only where the
  corresponding complete physical schema defines that default. An absent
  witness is never an empty dependency list.

The result exposes ordered direct edges, each observed package's authored
edges, a sorted original closure, the existing selector's family/version
winners, and a sorted selected closure. Each staged wire list is checked
against the same selector at that package boundary before its witness can
be used for the root. Internal comparison ignores wire list ordering (indices
into an actual package are the payload reader's responsibility). Nothing
emits if a required package or header is missing, a witness is inconsistent,
a cycle or incompatible major occurs, or the stock ten-node path bound is
exceeded. Stable numeric release URLs are required. Mixed HTTP/HTTPS schemes
for one URL family are refused rather than normalizing owner strings or
claiming parity for stock's order-dependent alias behavior.

The test exercises synthetic missing, extra, and contradictory staged
evidence and additionally stages independently decoded headers emitted by
pinned stock Weaver 0.29.0 for `transitive-provenance` and
`compatible-version-conflict`. It compares the graph selection against the
root's actual stock wire and preserves the superseded version as an observed
owner. A later production adapter still needs to prove that selected symbols'
owners and payloads can be read back independently; the header check does not
imply such payload parity.

## Exact aliases and inadmissible selected symbols

`test-staged-owner-choice.sh` derives three small variations of the authored
compatible-version fixture and independently packages each source with the
pinned stock CLI. With the **same numeric version** at distinct HTTP and HTTPS
owner URLs, stock selects HTTPS for authored A,B and HTTP for B,A in this
fixture, including their distinguishable metric and span payloads. The staged
graph refuses either order and names both exact URLs; it does not collapse
the two witnesses into a normalized owner or claim stock tie-break parity.

With a single scheme and selected C v1.2, stock refuses when the metric is
absent or excluded from import by its selected definition, despite an
independently available C v1.1 row. CUE also refuses both cases, reporting
absence versus exclusion separately. A stock and native positive with only
A and C v1.1 shows the old metric is valid in its own exact graph; that is
not a fallback permission. The CLI variant reads only explicit local artifacts
and returns no report on refusal.
