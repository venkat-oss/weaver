# External CUE attribute advice for local span replay

The explicit `--cue-live-policy-file` option adds operator-authored advice
to the bounded CUE local JSON span replay route. This is separate from
authoring or package/check policy, which does not see observed telemetry.

```cue
package organization

liveAdvicePolicy: forbidden: "lab.active": "This lab attribute is restricted."
```

```sh
weaver registry live-check --v2 --skip-policies \
  --cue-file registry.cue --cue-live-policy-file organization.cue \
  --input-source samples.json --input-format json --format json
```

Use one concrete local CUE policy file of up to 64 KiB, with 1–64 exact
attribute keys and nonempty messages up to 256 runes. Weaver evaluates the
complete public policy configuration in isolation and consumes only the
validated concrete data. An external policy cannot add or rewrite registry
fields or supply a sample; no telemetry values are sent into the policy
projection. Each observed occurrence of a forbidden key gets its own
`org_restricted_attribute` violation with the original span name and
attribute key, and continues through the ordinary finding filters,
statistics and threshold. `--skip-policies` skips registry policy only,
not this selected live advice.

Inputs are regular local JSON files of up to 1 MiB, at most 128 spans
with up to 32 scalar attributes each, with no resource or scope
context, events or links. Output is built-in JSON on stdout. This option
does not admit any listener or network source, custom templates,
preprocessors/data, legacy advice options, additional CUE advice
switches, or arbitrary CUE programs over sample values. Unsupported
policy or samples refuse before emitting a partial result.

Run `test-external-live-advice.sh` with a pinned stock and separately
compiled candidate to compare actual custom stock findings, occurrence
and report counts, filtering, threshold, malformed input and refusal
controls. `--oracle-only` checks stock and a direct CUE decision table,
not the compiled CUE CLI or a template engine retirement.
