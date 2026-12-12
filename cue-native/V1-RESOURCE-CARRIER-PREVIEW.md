# Historical V1 telemetry resource source preview

This pure CUE qualification is not a new CLI command, a resolved registry,
or an evolution mapping. It admits two ordered source shapes: the historical
`telemetry_experimental` resource declaration with `auto.version`, and the
declaration with `distro.name` followed by `distro.version`. The shape does
not establish the input's release, ownership, or lifecycle meaning. The
verifier checks separately that the two historical fixture bytes are genuine.

The receipt retains the typed **parsed authoring document** and supplied local
path. It keeps `type: resource`, the authored `telemetry` prefix, short
attribute IDs, order, text corrections, and the distinction between omitted
and explicitly empty optional fields. It does not retain YAML comments,
whitespace, or lexical quoting. The fixture harness uses strict duplicate-key
and alias rejection before evaluating the CUE contract. This is a test-only
PyYAML decoder, not a proposed alternative to the existing strict Rust
staging used for V1 event-body preview.

Ordinary mixed normalization still refuses both original resources with
and without source retention. This proof provides neither an admitted
`#ResolvedRegistry` nor a materialized or publication artifact. It reports
`publication_refused`, `reverse_mapping: unavailable`, and
`rollout_authorized: false`. It does not infer equivalence between an old
auto-instrumentation-agent version and an agent-or-distribution version,
and cannot supply an inverse for newly added distribution identity.

## Qualification

Run with Python 3.11+, PyYAML, and the checked pinned Linux amd64 CUE 0.17.1:

```sh
CUE=/path/to/pinned/cue cue-native/qualify-v1-resource-carrier-preview.py
```

The script compares the strict parsed input with CUE's parsed view for
both unmodified historical files, checks the complete source-only receipt,
tests fresh text correction and presence distinctions, and checks exact
fail-closed controls. It reads no network sources and requires no compiled
Weaver, Cargo, host route, or telemetry transport.

Fixtures are unmodified upstream OpenTelemetry Authors' files, available
under Apache-2.0 in each source tag:

- [v1.21.0 resource declaration](https://github.com/open-telemetry/semantic-conventions/blob/v1.21.0/model/resource/telemetry_experimental.yaml)
  and [license](https://github.com/open-telemetry/semantic-conventions/blob/v1.21.0/LICENSE).
- [v1.22.0 resource declaration](https://github.com/open-telemetry/semantic-conventions/blob/v1.22.0/model/resource/telemetry_experimental.yaml)
  and [license](https://github.com/open-telemetry/semantic-conventions/blob/v1.22.0/LICENSE).
