# Compare legacy Weaver and the unified CUE model

Legacy stays the default. Use `--cue-file` with V2 check and package to opt
in. Don't also pass `-r`. The example uses the existing
`cue-metric-markdown` generation target.

From the repository root, with CUE 0.18.0 and a default fork build:

```sh
WEAVER=/path/to/stock-0.29.0/weaver WEAVER_CLI=/path/to/fork/weaver \
  CUE=/path/to/cue cue-native/test-try-both.sh
```

The demo imports one flat V2 metric YAML file once, then reuses the typed model
for check, package, and Markdown. Package adds publication metadata separately.
It compares decoded package data and exact Markdown bytes. A conflicting CUE
overlay is rejected by both check and package without creating an artifact.

This controlled fixture skips policies to isolate the model comparison, not
as a production recommendation. Legacy reports YAML authoring warnings that
do not apply to the imported snapshot. The demo does not establish parity for
custom templates, policies, or other registry shapes.
