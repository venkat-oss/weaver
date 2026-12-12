# Contextual OTLP projection oracle

Opt-in, test-only proof. From the repository root, run:

```sh
CUE=/absolute/path/to/cue WEAVER=/absolute/path/to/stock/weaver \
  python3 cue-native/qualify-cue-otlp-context-plan.py
```

Uses CUE v0.17.1 and the exact stock Weaver v0.29.0 qualification binary
(SHA-256 in the runner). No fork binary, Cargo build, or remote endpoint is
needed. Stock starts on ephemeral loopback ports with an isolated registry.
The test runner sends protobuf from the observed half of `input.cue`; the
same observations are evaluated by `context-plan.cue` against the authored
selectors. Input is synthetic, not captured telemetry. Each simulated export
contains one resource, one scope, and one span or gauge.

Compares nine selected report rows, in order, for a baseline and a fixture
with just the middle scope integer changed. The selected projection preserves
resource/scope occurrences, scalar fields, span identity, the exact integer
and double types of gauge values, and nanosecond timestamps. Excludes advice,
counters, policy results and unmodeled report fields from parity claims. The
stock report's entity counts separately check that all three context pairs
were emitted. Invalid or incomplete inputs must emit no plan.

This is not a registry schema or a transport interface. Neither the production
CLI nor its testing defaults are changed. The temporary typed plan projects
records for comparison only and explicitly declines transport admission.
