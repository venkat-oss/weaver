# Published history and current base signal readback

The specific stock published diamond has a direct metric re-export A with
an empty authored dependency list and a physical wire reference to C v1.1.
A direct span re-export B does have an authored dependency on C v1.2.
Both versions of C are independently supplied. Pinned stock resolves the
root's requested base metric and span at exact C v1.2.

To check this precise shape, supply the same independent packages as
[the historical witness](PUBLISHED-DEPENDENCY-WITNESS.md) plus a
`publishedPairReadbackRequest` containing the root's authored header and
one metric and one span request. The request supplies the witness's symbol
list, so the current report cannot select a different authored query:

```sh
cue export cue-native/registry.cue cue-native/staged-dependency-graph.cue \
  cue-native/staged-dependency-payload.cue cue-native/published-dependency-witness.cue \
  cue-native/published-metric-span-readback.cue witness.cue -e publishedMetricSpanReadback
```

The report keeps three facts distinct:

- **History:** A's exact old owner is read from its physical wire index and
  verified against independently supplied old C data; the historical receipt
  never asserts an authored A → C edge.
- **Graph input:** The root authored pins are independent of the stock root
  product. The root selector uses the validated direct published wire
  closures as candidates. Its observed authoring map still reports A: [].
- **Current readback:** The compatible selected exact owner is C v1.2.
  Each signal's typed payload, ordered bindings, and explicit requirement
  presence are read from independent selected C v1.2 rows. An absent or
  excluded winner is an error, not permission to use the old payload.

The guarded two-branch report refuses invented edges, absent independent
history, forged history and unavailable selected signals. The existing
strict staged resolver and publisher are unchanged; the strict resolver
still refuses this historical graph by design. This lane does not construct
a root publication, attest provenance of fetched bytes, admit remote
resolution, support arbitrary histories or URL aliases, or validate
unrequested symbols. It checks requested base signals only. It does not
validate refinements, even the wire alias with the same ID as a requested
base; this report cannot authorize publication.
