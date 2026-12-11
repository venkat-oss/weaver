# Generate metric namespace reports with a local CUE package

This target covers the grouped-metric report workflow from
[Weaver code generation](../docs/codegen.md). Supply one local
`generator.cue` and a validated V2 CUE registry:

```sh
weaver registry generate --v2 --skip-policies --cue-file registry.cue \
  --templates ./generator -D heading=Inventory -D stable_only=true \
  cue-local-metric-tree ./out
```

The closed `weaver.generator.metric-namespaces/v1` context contains
lexically sorted namespaces and metric rows (name, brief, instrument, unit).
Definitions marked `code_generation.exclude: true` remain canonical but are
not selected for generation. The typed boolean `stable_only` defaults to false.
Here is a generator producing one Markdown file for each namespace:

```cue
package generator

import "strings"

generatorOutput: {
    version: "weaver.generator.metric-tree/v1"
    files: [for ns in generatorInput.namespaces {
        path: "metrics/\(ns.root_namespace).md"
        contents: "# \(generatorParameters.heading): \(ns.root_namespace)\n\n" +
            strings.Join([for m in ns.metrics {
                "\(m.name) [\(m.instrument); \(m.unit)] \(m.brief)\n"
            }], "\n")
    }]
}
```

Only `metrics/<selected-namespace>.md` files are allowed. Namespace and
filename validation, 1–16-file/per-file/total-byte limits, and publication reuse
the [bounded local generator](LOCAL-FLAT-FILES.md). Both CUE and the host check
namespace authorization; the existing output directory, malformed input,
unsupported selected namespaces and invalid plans never get partially
overwritten. The Linux host installs the complete tree with one atomic
no-replace rename. Use a fresh output directory under a caller-owned parent.

The comparator uses the stock grouped-metric filter with a bounded report
template and matches file contents and `stable_only` filtering across two
namespaces. This is a replacement for that workflow, not qualification of
the full stock template from the code-generation guide. For example, the
guide's configurable filename transform and filter options such as
`exclude_root_namespace` have no compatibility contract here. CUE validates
the selected namespace paths rather than translating MiniJinja or jq.
Imported metrics and nested attribute selection are outside this target's
scope.
