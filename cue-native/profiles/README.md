# Fixed CUE policy profiles

**Metric naming** checks only two rules: metric briefs end with a period,
and a metric name is not a dot-delimited namespace for another metric.
Pass one regular local canonical CUE registry model. The command exits
0 for an allowed model, 1 for findings/refusal, and 2 for invalid wrapper
usage. Structured diagnostics go to stderr; there is no output artifact.

```sh
cue-native/profiles/check-metric-naming.sh ./registry.cue
```

This opt-in script uses its checked-in `metric-naming.cue` and an empty
explicit config; it intentionally does not discover project Rego, finding
filters, or project output settings. It accepts no extra policy arguments,
and the profile rejects added/disabled CUE package rules, selectors or
exclusions. Do not substitute this for a general legacy `registry check`
that must consider other rules. It is not an arbitrary Rego translator and
does not change ordinary Weaver commands. CUE must be on PATH; set
`WEAVER_CLI` explicitly to use an audited Weaver executable.
