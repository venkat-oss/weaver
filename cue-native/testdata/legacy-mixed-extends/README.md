# Mixed legacy public attribute-group extension

The admitted subset is one local V1 public group extending a V1 public group
that defines its own scalar/array attributes with explicit requirements. The
base and child may be in separate files. The parent is found by the exact raw
V1 ID; only then is a leading `attribute_group.` removed to form the V2
`ref_group` inclusion. Base definitions become canonical local attributes
plus group uses, so the base use requirement is not copied onto the definition.

CUE retains the inclusion separately from the inline child references.
In this fixture an omitted child requirement inherits the base requirement,
an explicit one replaces it, and note/examples override only that child's
binding. Group-level metadata stays local: the child does not get the base
group's note. A new child reference can still resolve to a V2 local attribute
in the same input set.

The stock mixed and equivalent V2 packages match, as does the native package
and stock consumer of the resulting public group. The optional import
sidecar retains the original raw parent ID and authored omission. The mixed
lane does not admit private or external parents, nested extensions, prefixes,
or extending a non-group signal. Do not generalize this result to all V1
`extends` behavior.
