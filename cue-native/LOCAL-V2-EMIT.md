# Preview flat V2 registry examples on stdout

```sh
weaver registry emit --cue-local-directory -r ./registry \
  --v2 --skip-policies --stdout
```

This opt-in reads a flat local V2 YAML registry with a dependency-free
manifest. It validates all definitions in the same CUE snapshot before
handing base event, histogram, and span examples to the existing stdout
exporter. It accepts only scalar boolean, signed integer, double, and
string attributes on those signals. It does not read refinements as
additional emit targets. The test covers the first binding-level event
example and a histogram attribute above JavaScript's exact safe-integer
range. Span coverage checks the base span types, kinds, attributes, and
parent trace, and that sampling off emits nothing. As with stock Weaver,
the preview does not turn span-name templates, links, or refinements
into emitted span names, links, or additional spans.

The route requires explicit policy skipping and refuses a local policy
sidecar, alternate policy settings, unsupported source or resolution
options, diagnostics redirected to stdout, and endpoints, including
those in Weaver config. It does not send OTLP. It is a preview, not
wire-byte parity with stock: timestamps and SDK/resource provenance
metadata are not the same. The existing default and CUE-file modes are
unchanged.
