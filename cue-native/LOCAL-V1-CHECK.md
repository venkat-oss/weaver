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

## Publish the same V1 source as a V2 package

A package requires a local dependency-free `definition_manifest/2.0`
manifest. Name a fresh output directory outside the definitions:

```sh
weaver registry package -r ./definitions --v2 --cue-v1-directory \
  --skip-policies --resolved-registry-uri resolved.yaml -o ./published
```

This uses the same strict V1 snapshot and shared manifest validation. The
publisher validates and renders both artifacts before writing and does not
overwrite an existing package. Omitted stability publishes as
`development`. The legacy package route is unchanged without the explicit
CUE switch. This route does not accept policy sidecars or staged dependency
requests.
