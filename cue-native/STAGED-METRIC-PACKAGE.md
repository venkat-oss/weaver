# Publish a staged transitive metric offline

```sh
cue-native/package-staged-metric.sh OUTPUT ROOT_MANIFEST.yaml ROOT_IMPORTS.yaml \
  STAGED_MIDDLE_PACKAGE STAGED_LEAF_PACKAGE
```

This explicit shell adapter accepts one authored `definition/2` document
containing only one exact dotted metric import. The authored root manifest may
be a supported `definition_manifest/2.0` or legacy named manifest. A legacy
`registry_path` is not opened. Supply two independently obtained
`manifest.yaml` / `resolved.yaml` provider pairs; their order does not decide
which dependency owns the metric. The exact declared chain must be
root → middle → leaf, and both the original and selected metric owner must be
that leaf. This workflow does not fetch providers, resolve upgrades, expand
wildcards, or support local declarations, other signal kinds, or policies.

CUE snapshots each input, checks authored direct edges independently from
physical published dependency lists, checks the imported metric and its
attribute bindings against the defining leaf, and passes the proved result to
the usual canonical metric import and package projections. A source requirement
that was absent remains absent. The published binding order is qualified only
when it equals the canonical projection order; other orders refuse. The
output is a fresh directory; it is never merged with an existing directory.

Use single-document, unique-key YAML. This shell ingress uses CUE's YAML
decoder without a separate lexical duplicate-key checker: equal repeated
mapping keys can unify and conflicts fail. This shell adapter does not run stock checks or policies and does not change
the default `weaver registry package` route.

The equivalent host CLI route opts into strict YAML preflight for every input:

```sh
weaver registry package --v2 --skip-policies --staged-metric-request request.json \
  --resolved-registry-uri resolved.yaml -o OUTPUT
```

```json
{
  "root_manifest": "authoring/manifest.yaml",
  "root_definition": "authoring/imports.yaml",
  "providers": [
    {"manifest": "middle/manifest.yaml", "wire": "middle/resolved.yaml"},
    {"manifest": "leaf/manifest.yaml", "wire": "leaf/resolved.yaml"}
  ]
}
```

All YAML artifact paths are relative to the request directory and must be
regular files without symlink components. Identical duplicate YAML keys,
merge keys, unsupported tags, and multiple documents refuse before
publication. The CLI does not fetch anything or fall through to ordinary
registry resolution. It requires effective policy skipping and rejects
conflicting policy, source, and dependency-discovery options. As with the
shell adapter, only the exact metric-only, root–middle–leaf scope is supported.

The test locks the pristine upstream `transitive-provenance` fixture and
compares full decoded artifacts with pinned stock Weaver 0.29.0. It also
reads both packages through another authored stock consumer, checking the
exact leaf origin, omitted signal requirement, binding requirement, and
physical catalog references. Stock never provides a resolved root as input
to the native publisher.
