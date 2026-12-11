# Direct metric binding annotations

The typed registry distinguishes the V1 and V2 authoring contracts. A local
V1 direct metric reference with no `annotations` inherits its definition's
map. An authored map replaces it, including `{}`, which removes the
effective annotation field from the resolved binding. The authored sidecar
still records that empty map. V2 use-site annotations merge typed leaves
instead; an empty V2 map does not erase existing annotations.

This slice covers `code_generation.exclude` and `value.unbounded_size`
without changing dependency visibility, including a direct annotated binding
whose omitted requirement uses the canonical recommended default. The
definition's map is not changed by consumer-specific behavior. V1 annotated
metrics that extend a group refuse instead of silently using V2 composition.
Other V1 signal bindings and annotation namespaces are not supported by
this slice.

The stock oracle checks both complete manifests and decoded resolved packages
after remapping physical catalog indices, and compares authored vs effective
data separately. Run `cue-native/test-legacy-direct-annotations.sh` with
pinned Weaver and CUE. Set `WEAVER_CLI` to verify the built candidate package
entry point; otherwise it verifies the local CUE package command.
