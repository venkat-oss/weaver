# Publish one named metric and span from the same staged diamond

`cue-native/package-staged-paired.sh OUTPUT_DIR ROOT_MANIFEST.yaml
ROOT_IMPORTS.yaml PACKAGE_A PACKAGE_B PACKAGE_OLD PACKAGE_NEW` packages
one exact base metric and one exact base span. It accepts an import-only
V2 root; no wildcard, extra declaration, or stock-generated root is input.

The same authored dependency graph proves both signals and their exact
selected provider. CUE rereads each defining, exposing, and selected
same-ID alias as applicable, rejecting a missing winner instead of using a
superseded payload. The shared `#ResolvedRegistry` keeps each signal's
requirement presence and owner. Publication reuses the common catalog
projector, so an identical selected attribute appears once even with
different signal binding requirements. Span ordering is retained as before.
The current metric publisher accepts only the canonical sorted order and
rejects anything else rather than silently rewriting it.

The checked-in test compares both files with the pristine stock diamond
and a derived provider that exercises a shared exact binding. A downstream
stock registry consumes both derived outputs via local overrides. Negative
controls verify alias tampering, missing winning symbol, wildcard and
non-import input, and preserving a pre-existing package.

The shell stages only local explicit provider pairs, without fetching or
policy evaluation. It uses the staged-diamond shell's CUE YAML decoder,
not the separately strict Rust ingress, and does not alter CLI flags.
