# V2 metric config annotation

The canonical metric and metric-refinement models accept one additional
explicit namespace, `config`, whose content is recursively typed JSON:
null, boolean, number, string, array, or a string-keyed object. This does
not open arbitrary annotation namespaces or add `config` to other signals.

Numeric publication is deliberately bounded to a proven stock wire scope:
signed i64 and unsigned u64 integers, and decimals between -100,000,000
and 100,000,000 with at most six decimal places. The package projection
tests the decimal value with exact arithmetic, retaining the original
numeric value and integer/decimal distinction. It explicitly refuses
outside this conservative scope instead of rounding, underflowing, or
producing unreadable YAML. Pure authored CUE data is not narrowed.

Refinements merge objects recursively. A present non-object child,
including an array or null, replaces the parent at that key. An absent
child retains the parent; an empty object preserves inherited keys when
overlaid onto an object and remains explicit when introduced on its own.
Authored and resolved copies have distinct roles: the authored patch
survives YAML-to-CUE import, and the package emits the resolved merge.

`test-v2-metric-config-annotations.sh` uses the original V2 refinements
fixture and one derived control registry. It compares the metric and
refinement annotation maps through package wire with pinned stock and
checks stock dependency readback of both wires. The controls cover nested
object/array/scalar replacement, explicit null, missing vs empty, exact
large integers and int/decimal/bool distinctions. A foreign namespace is
accepted by stock but intentionally remains outside the closed native
model. Supply `WEAVER_CLI` for the same compiled publication comparison.

This is a scoped authoring/resolution/publication improvement, not a
change to default stats dispatch or arbitrary native provider readers.
