# Authored V2 attribute stability alias

A top-level attribute definition in raw `definition/2` YAML may spell
development stability `experimental`. It follows stock Weaver 0.29.0:
the authored input retains its original spelling, while the shared
canonical model, policy facts and package wire contain `development`.
The alias is normalized where raw V2 attributes enter the canonical graph.
It is not a sixth canonical stability rank, and downstream consumers do
not need a separate check for this spelling.

The importer does not rewrite a source file or synthesize a source
archive. If using a raw source snapshot, preserve the actual YAML bytes
or use its existing authenticated archive mechanism as applicable;
a canonical package cannot reconstruct the original spelling.

This is limited to top-level raw V2 attribute definitions. It does not
relax canonical CUE, imported package artifacts, enum members, or other
signal types. Unknown spellings remain errors. It does not change how any
warnings are generated or rendered.

`test-v2-attribute-experimental-alias.sh` compares the pinned stock
stability finding for an RC metric with the complete CUE finding over the
same authored attribute. It also checks exact decoded stock/native
manifest and resolved package equality, native byte equality against the
same model authored as `development`, and no writes for canonical
`experimental`. Set `WEAVER_PACKAGES` to the locked official packages
checkout, and `WEAVER_NO_REGO_CLI` to a built restricted executable for
additional CLI policy-denial and unknown-spelling no-write checks.
