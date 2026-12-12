# Opt in to scoped stock Markdown rendering through CUE

    weaver --quiet registry diff --v2 -r ./head --baseline-registry ./baseline \
      --format markdown --cue-stock-markdown

Both paths must be explicit local V2 registry folders. Weaver uses the
same resolver and typed V2 diff as the regular command, then renders
its stock Markdown presentation through the embedded CUE projection.
The resolver retains its existing behavior for dependencies of those
registries. This is an explicit renderer, not a new resolver or a
generic replacement for Jinja or jq.

The report goes to stdout only. Output paths, alternate evolution or
CUE-snapshot routes, future and explicit alternate resolution modes,
and matching configured, explicit, or ambient Markdown templates are
refused. Registry attribute, metric, event, span, and resource
changes are supported for the stock sections. Attribute-group changes
and change types not represented by those sections are refused, instead
of omitting stock-hidden changes. The type/shape check runs before
printing any Markdown bytes. Explicitly requested diagnostics retain
the existing diagnostics behavior.

This opt-in leaves default routing, custom templates, ordinary command
JSON, and other diff/evolution modes unchanged. It requires the
supported CUE executable on PATH, used offline in a private renderer
workspace. Do not redirect stdout over an existing report until after
a successful result, since the shell opens the output independently.

Run:

    python3 cue-native/qualify-stock-markdown-opt-in.py /path/to/pinned-bin

For the actual CLI boundary, set both `WEAVER_STOCK_MARKDOWN_DEFAULT`
and `WEAVER_STOCK_MARKDOWN_ALLOFF` to the corresponding verified build
artifacts. The qualifier compares stock bytes, legacy custom modes,
and the pre-dispatch and renderer failure boundaries.
