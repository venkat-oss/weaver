# V1 span use-site stability

V1 can set a stability on a span attribute reference independently of the
attribute declaration. The CUE V1 adapter keeps the effective local override on
the resolved binding rather than changing the base declaration, unrelated uses,
or V2 authored-reference grammar. An explicit null is stock-equivalent to
omitting the override. Omission, explicit null, and an explicit value equal to
the inherited stability can share the same wire output.

Use retained-source mixed import when authoring presence matters. The read-only
V1 directory check archive can return original source bytes separately. The
archive is not a canonical registry package, and its presence does not make
stock wire a reversible source format. Wire-only directory publication refuses
explicit V1 span binding stability before any output. Same-kind V1 span
refinement use-site overrides also remain unsupported.

The stock oracle is a small derived case using two unmodified declaration and
binding records from the pinned SemConv v1.40.0 Elasticsearch span and DB
registry, plus omitted/null/stable controls. It compares all ordered binding
occurrences and the complete dereferenced wire; irrelevant catalog index
numbering may differ. It intentionally drops unrelated bindings and the
pristine span's `trace.db.common.minimal` parent, which requires a wider
authored private-helper dependency chain. This is not a pristine whole-file or
whole-corpus qualification.
