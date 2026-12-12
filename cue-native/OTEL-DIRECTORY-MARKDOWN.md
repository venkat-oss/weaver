# Generate and update OTel Markdown from a local V2 registry

The explicit `cue-otel-signals-markdown` target accepts original
`definition/2` YAML in a flat local directory, without first converting
it to standalone CUE files:

```sh
weaver registry generate --v2 --skip-policies -r ./registry \
  cue-otel-signals-markdown ./generated
weaver registry update-markdown --v2 -r ./registry \
  --target cue-otel-signals-markdown --dry-run ./docs
weaver registry update-markdown --v2 -r ./registry \
  --target cue-otel-signals-markdown ./docs
```

This input route reuses the strict local directory snapshot, canonical
model, and existing explicit native page and snippet projections. It
reads a flat collection of V2 models (and optionally a dependency-free
manifest). Successful runs and stale dry runs keep directory-loader
warnings. A later fatal rendering error may report only that error; this
does not match the full legacy diagnostic stream. It rejects remote or archive locations,
symlinks, dependency overrides, unsupported source options, and directory
policy sidecars. Generation requires an explicit effective policy skip;
snippet updating has no policy options, and will reject a configured
policy rather than skipping it silently. Standalone `--cue-file` inputs
retain their existing behavior. No Jinja/jaq files or user template
parameters are accepted by this target.

Generation uses a new output directory and refuses to overwrite one.
Snippet markers must be in the existing supported literal forms; they
are not arbitrary jq. A validation error or unsupported marker prevents
editing any Markdown files. A stale dry run reports differences without
writes; an unchanged normal run does not rewrite the file.

The stock example uses a separately supplied `docs/markdown` Jinja/jaq
target and its fixture parameters, not an embedded stock documentation
renderer. The native option does not redirect or disable any caller
template. Qualify original-directory behavior against the pinned stock
eight-page tree and five-marker document using
`qualify-otel-directory-markdown.sh` with `WEAVER`, `WEAVER_CLI` and
`WEAVER_PACKAGES` set. This is a specific presentation contract,
not arbitrary template or full legacy warning parity.

## Entity-only pages and markers

The explicit `cue-otel-entity-markdown` target also takes `-r ./registry`
with original flat local V2 YAML. It uses the same strict directory reader
as the mixed target, but only produces entity namespace pages or updates
literal entity markers:

```sh
weaver registry generate --v2 --skip-policies -r ./registry \
  cue-otel-entity-markdown ./generated
weaver registry update-markdown --v2 -r ./registry \
  --target cue-otel-entity-markdown --dry-run ./docs
```

Generation produces only `<namespace>/entities.md`, not the full stock
Markdown tree. A matching normal update uses the same renderer as the
dry run. This route needs both the explicit entity target and explicit
registry input. No default target, template configuration, policy,
Jinja or jq expression is substituted. Existing explicit `--cue-file`
flows are unchanged.
