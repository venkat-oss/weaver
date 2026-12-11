# Native stable metric binding comparison

Stock Weaver's V2 upstream example
`tests/v2_check_baseline/next/comparison_after_resolution_error.rego` can be
replaced by this CUE policy file:

```cue
package registry
packagePolicy: legacy_stable_metric_binding_comparison: true
```

Run `registry check --v2 --cue-file CURRENT.cue --cue-policy-file POLICY.cue
--cue-baseline-file BASELINE.cue`. The two CUE inputs are resolved separately;
the host projects comparison facts from the verified baseline. Omitting the
baseline, or providing a facts declaration instead of a baseline snapshot, is
not a way to bypass the check.

For each retained metric name, every effectively stable attribute key bound
in the baseline must still be bound and effectively stable in the current
registry. The stock example compares neither the containing metric's
stability nor the binding's requirement: removing an opt-in stable attribute
denies; a requirement-only change or a removed unstable attribute does not.
A missing whole metric is outside this rule. This preserves the example's
legacy `semconv_attribute` violation ID, context, and text; diagnostic
provenance names the CUE policy path rather than the legacy registry path.

Run `test-stable-metric-binding-comparison.sh` with pinned stock Weaver and
CUE. It compares the pristine upstream fixture and three behavior controls
against the actual stock Rego program; set `WEAVER_CLI` to a compiled profile
to exercise native CLI parsing and baseline enforcement too. This gives the
specific custom workflow a native path even in a no-Regorus build, not a
general Rego interpreter or compatibility guarantee for other custom rules.
