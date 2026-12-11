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

Two supported historical shapes carry information that the stock wire
cannot represent: sensitivity tags on the unused private URL helper, and
`renamed_to` prose on an uncategorized V1 attribute deprecation. Check can
validate these definitions, and `import-mixed.sh --with-sources` returns
the original authored values. The directory package returns only stock
artifacts, so it refuses either shape before writing instead of discarding
the source-only detail. A genuine rename still requires a valid canonical
target. The stock legacy route is unchanged.

## Explicit recursive V1 directories

Add `--cue-v1-recursive` beside `--cue-v1-directory` to check or publish a
nested directory. The existing flat mode and stock mode are unchanged.
Relative paths keep differently scoped files with the same basename
distinct, and one frozen, path-sorted inventory feeds the same V1 and
canonical CUE validation.

The recursive lane accepts at most 32 YAML definitions, 16 subdirectories,
three nested levels, and 64 entries in total. Package requires one regular
root definition manifest; check rejects a manifest. Policy files, nested
manifests, unknown files, symlinks, parent traversal, and special files are
refused. Point at a stable local directory, not a tree being changed during
validation. As with the flat mode, policy skipping remains explicit and there
is no fallback after a native error.

### Optional read-only authored source archive

Add `--cue-v1-source-archive json` to an explicit V1 directory check to emit a
single JSON envelope to standard output after the same strict snapshot and
canonical validation pass. This is not a registry package: it emits no files
or stock artifacts and does not alter ordinary check output. The only authorized
format is `json`; diagnostics must remain on standard error. It includes sorted
root-relative logical paths, original UTF-8 YAML bytes (as JSON strings), byte
lengths, and SHA-256 digests, with no physical source paths. It intentionally
includes source-only material; review before sharing. An archive's digests
establish integrity against an independently trusted snapshot, not identity
or authorization on their own. The archive projection is limited to 256 KiB
of frozen authored input bytes, in addition to existing directory limits.
