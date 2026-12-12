# Fixed CUE policy profiles

**Metric naming** checks only two rules: metric briefs end with a period,
and a metric name is not a dot-delimited namespace for another metric.
Pass one regular local canonical CUE registry model. The command exits
0 for an allowed model, 1 for findings/refusal, and 2 for invalid wrapper
usage. Structured diagnostics go to stderr; there is no output artifact.

```sh
weaver registry check --v2 --cue-file ./registry.cue --cue-policy-profile metric-naming
```

The named CLI option is opt-in. It checks one regular local CUE file
without dependencies, rejects legacy policy overrides and nonempty
`[check]` command configuration, and never selects a profile for ordinary
checks. Earlier binaries can use
`cue-native/profiles/check-metric-naming.sh ./registry.cue`.

The opt-in script uses its checked-in `metric-naming.cue` and an empty
explicit config; it intentionally does not discover project Rego, finding
filters, or project output settings. It accepts no extra policy arguments,
and the profile rejects added/disabled CUE package rules, selectors or
exclusions. Do not substitute this for a general legacy `registry check`
that must consider other rules. It is not an arbitrary Rego translator and
does not change ordinary Weaver commands. CUE must be on PATH; set
`WEAVER_CLI` explicitly to use an audited Weaver executable.

The named CLI intake requires Linux with `openat2` and a trusted procfs
descriptor directory. Supply a UTF-8 `.cue` file of at most 4 MiB via a
path without symlink components. Weaver never reopens that path during
evaluation. Do not edit the model in place during capture; use atomic
replacement to publish a new model.
