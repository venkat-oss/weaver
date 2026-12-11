# Generate attribute namespace Markdown with a local CUE package

```sh
weaver registry generate --v2 --skip-policies --cue-file registry.cue \
  --templates ./generator cue-local-attribute-tree ./out
```

The local `generator.cue` receives ordered, visible local attribute namespaces
from the validated canonical registry (namespace name and each attribute's
key and brief), in the closed `weaver.generator.attribute-namespaces/v1`
context. Supply `-D include_namespace=my` to narrow the allowed output to an
existing namespace. Empty selections producing no files are refused.

For example, place this in `./generator/generator.cue`:

```cue
package generator

import "strings"

generatorOutput: {
    version: "weaver.generator.attribute-tree/v1"
    files: [for ns in generatorInput.namespaces
        if generatorParameters.include_namespace == "" ||
            ns.root_namespace == generatorParameters.include_namespace {
        path: "attributes/\(ns.root_namespace).md"
        contents: "# \(ns.root_namespace) Attributes\n\n\n" +
            strings.Join([for a in ns.attributes {"- `\(a.key)` - \(a.brief)\n"}], "")
    }]
}
```

Only `attributes/<namespace>.md` outputs are supported. Each name must be
a safe lower-case ASCII filename and match a selected canonical namespace.
There can be 1–16 distinct files, at most 64 KiB each and 256 KiB together.
Both CUE and the host validate the complete plan before publishing.

The same [Linux local generator](LOCAL-FLAT-FILES.md) input, trust and
no-clobber constraints apply. The host creates only the literal `attributes`
subdirectory within private staging, then installs the full tree in one
atomic no-replace rename. There is no arbitrary tree or Jinja/jaq translation.
