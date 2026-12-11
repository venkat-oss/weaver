# Check local V1 definitions with CUE

Use an explicit V1 source check on a flat directory:

```sh
weaver registry check -r ./definitions --cue-v1-directory --skip-policies
```

This uses the same typed CUE registry and canonical validation as the V2
path. It freezes up to 32 local YAML files before resolving their cross-file
references. V1 normalization preserves authored numeric values and omitted
fields; it does not reuse the V2 authoring-policy format.

This validation-only command requires effective policy skipping. It does
not accept policy sidecars, a manifest, external dependencies, archives,
symlinks, legacy policies, or a baseline. Unsupported definitions fail
with a diagnostic rather than falling back to the legacy resolver. The
ordinary check remains unchanged when the flag is absent.
