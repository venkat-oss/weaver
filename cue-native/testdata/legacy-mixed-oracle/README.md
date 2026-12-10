# Mixed definition/1 and definition/2 packaging oracle

Stock Weaver v0.29.0 with `registry package --v2` packages a mixed root via
the V1 resolver and reports `MixedRegistryUsesV1Path`. Its wire format is still
`resolved/2.0`. Do not infer which resolver ran from the published format.

In this fixture, the V1 attribute group only declares a local attribute. The V1
metric uses the V2 attribute, and the V2 metric uses the V1 attribute with its
own ordered examples. Converting only this V1 file to equivalent V2 declarations
produces the same manifest, registry, and downstream behavior, without the
fallback warning.

A first native import path can normalize this exact subset: lift V1 attribute
group definitions into local attributes, translate metric groups using
`metric_name`, preserve authored signal requirement presence and binding
overrides, and index both input formats together before resolving references.
Keep the original format and declaration location separate from the canonical
schema owner. The package's downstream provenance identifies the publishing
registry, not the originating YAML file; exact source recovery therefore
requires retaining authoring metadata separately. Do not key all bound
attribute variants by the canonical attribute name alone.

This is a stock oracle, not an implementation or blanket V1 conversion
guarantee. V1 group extensions, prefixes, imports, includes, arbitrary legacy
metadata and compatibility of diagnostics beyond the fallback warning are
outside this fixture.

## Native input for this subset

Pass local, single-document definition files explicitly (not the manifest):

```sh
cue-native/import-mixed.sh legacy.yaml modern.yaml > registry.cue
weaver registry package --v2 --skip-policies --cue-file registry.cue \
  --cue-file publication.cue --resolved-registry-uri resolved.yaml -o packaged
```

Supply the publication schema URL and stability in `publication.cue` as for
any other native package. The importer preserves one typed registry authority
and does not run policies or perform repository or manifest discovery.
`--with-sources` also exports an ordered sidecar containing input paths and
original YAML values (not comments or byte-for-byte formatting); this includes
local absolute paths. The sidecar is not used to resolve the registry.

This lane accepts local scalar/array attribute definitions and plain metric
references with explicit binding requirements. It requires at least one V1
definition, and does not replace the direct V2 importer. Unsupported source
formats, constructs and duplicate declarations are rejected rather than
silently stripped. Stock and native package equivalence is qualified by the
fixture, not asserted for arbitrary legacy registries.
