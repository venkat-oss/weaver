# Publish a named base span from a staged diamond

`cue-native/package-staged-span.sh OUTPUT_DIR ROOT_MANIFEST.yaml ROOT_IMPORTS.yaml
PACKAGE_A PACKAGE_B PACKAGE_OLD PACKAGE_NEW` publishes one exact named base
span from explicit local artifacts. Each package directory needs
`manifest.yaml` and `resolved.yaml`; supply the two direct branches and their
two compatible leaf versions. Input order of those physical directories
does not select a winner, and legacy authoring paths are not followed.
The root authoring document must be an import-only V2 definition with
exactly one named span. A stock-generated root package is not an input.

The checked CUE graph and same-ID refinement evidence are evaluated once
against the staged documents. The validated handoff populates the shared
`#ResolvedRegistry`, so the standard package publisher emits the public
wire shape. The canonical span retains the selected exact owner and
explicit requirement separately from the defaulted semantic requirement.
Its ordered attribute bindings and physical provenance indices come from
the independently selected published rows. The named alias uses the same
validated base payload; a forged or missing upstream same-ID alias cannot
become an invented alias at the root.

The stock comparison exercises an older offer through A, a newer compatible
version selected via B, exact decoded output, and publication by a downstream
stock reader with explicit local overrides. Separate controls prove preservation
of the supplied wire binding order, no fallback to a superseded span, and
no overwrite.

This scoped shell adapter needs CUE v0.17.1 and GNU file tools. It makes no
claim of arbitrary dependency or named refinement support, remote fetch,
policy execution, or general strict YAML parser parity. The shell follows
CUE's authored YAML decode. Use the strict host staging seam when extending
the normal CLI, including exact rejection of duplicate YAML keys.
