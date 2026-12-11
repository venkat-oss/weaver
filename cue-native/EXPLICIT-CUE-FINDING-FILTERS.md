# Filter findings from an explicitly selected CUE policy

For explicit CUE registry check and package, `--cue-policy-file` opts into
the same typed `[[policy.finding_filters]]` config used by the legacy policy
host. For example, suppress one naming finding for frontend metrics only:

```toml
[[policy.finding_filters]]
exclude = ["naming_convention_metric_brief_period"]
signal_type = "metric"
signal_names = ["demo.front*"]
context = {brief = "Frontend brief"}
```

The policy is still evaluated from the validated canonical registry.
Each filter excludes exact finding IDs, matched against every supplied
signal-type, glob and context scope. Context matches the given subset with
typed equality. A signal-scoped filter never matches a finding without
the corresponding signal field. Remaining finding order is preserved.
Invalid globs fail before validating or publishing; schema errors, missing
baselines, and policy evaluation errors cannot be suppressed.

Run, for example:

```sh
weaver --config policy.toml registry package --v2 --cue-file registry.cue \
  --cue-policy-file rules.cue --resolved-registry-uri resolved.yaml -o published
```

The same immutable CUE inputs supply validation, findings and both package
files. Checks happen before creating a parent or writing output; a filter
does not grant permission to overwrite. Configuration-only selection of
the CUE policy does not opt in. Registry sidecar, staged artifact, live,
and other command lanes keep their prior restriction. Rego paths, coverage
and timeout are not handled by this CUE policy route.

`test-explicit-cue-finding-filters.sh` independently compares stock selection
with unfiltered CUE policy output. Set `WEAVER_CLI` to the compiled candidate
for native check and package parity, exact allowed package contents, and
baseline model/policy failure isolation. See also the package policy and
policy parity matrix scenarios.
