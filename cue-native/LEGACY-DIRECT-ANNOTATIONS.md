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
metrics that extend any group outside the direct private helper scope below
refuse instead of silently using V2 composition.
Other V1 signal bindings and annotation namespaces are not supported by
this slice.

The stock oracle checks both complete manifests and decoded resolved packages
after remapping physical catalog indices, and compares authored vs effective
data separately. Run `cue-native/test-legacy-direct-annotations.sh` with
pinned Weaver and CUE. Set `WEAVER_CLI` to verify the built candidate package
entry point; otherwise it verifies the local CUE package command.

## One private legacy helper

A direct V1 metric child can inherit one local private helper's typed binding
annotations. Omitting an inline annotation preserves the helper's map; an
explicitly authored map replaces it, even when empty. An absent helper map
does not widen this annotation-specific extension route. The helper remains
private, and the catalog retains its independently bound variant even if
no child uses it.

Nested helpers, annotated helper consumers other than direct metric children,
and public group annotation replacement remain unsupported. This rule never
runs as part of ordinary V2 group annotation merge.
