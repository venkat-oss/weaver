# Policy selection and packaging effects

Pinned stock Weaver 0.29.0 does not implicitly select the OpenTelemetry
Weaver Packages policy suites. By default, the Rego-enabled CLI loads bundled
`semconv` helpers (not a deny suite) and recursively discovers non-hidden
`*.rego` files in the selected registry. `--policy` or `[policy].paths`
loads additional files and directories. `--skip-policies[=true]` overrides
selection and `--skip-policies=false` overrides a configured skip. The
38-case official policy oracle selects its policy directory explicitly.

| Stock V2 package case | Exit | Output |
| --- | --- | --- |
| Unselected official brief rule | 0 | Both files; no policy finding |
| Selected via CLI, project config, or registry discovery | 1 | No new parent; existing files unchanged |
| Exact scoped finding filter removes the only finding | 0 | Both files |
| Before-resolution-only policy | 0 | Unsupported-stage warning and both files |
| After-resolution denial tagged `information` | 1 | No new parent; report the informational finding as a denial |
| Manifest destination collides with an existing directory | 1 | Earlier `resolved.yaml` write can already have replaced a file |

The native local V2 route preserves default no-finding behavior with no
policy sidecar. Move supported explicit rules to `registry-policy.cue` in the
registry (restricted build), or use an explicit `--cue-file` and
`--cue-policy-file` (either profile). For this particular official rule use
`packagePolicy: metric_brief_period: true`. Validation, findings, and package
rendering complete against the same canonical snapshot before either output
file is written. Do not replace this with a separate check followed by an
unvalidated publish: files can change between those commands.

Treat a preexisting destination as a refusal on native publication, not an
occasion to reproduce stock's partial update. This is an intentional safe
difference, not a guarantee of crash-atomic publication; callers should
consume output only on success. The native route rejects unsupported
policy options rather than silently skipping them. Legacy finding filters,
coverage, and arbitrary Rego are not equivalent to CUE checks. A future
typed filter should select only produced findings by exact ID and optional
signal scope/context. It must not filter resolver or evaluator failures.

Run `test-policy-package-effects.sh` with `WEAVER_PACKAGES` pointing to a
local checkout containing the locked packages commit. It runs actual pinned
stock and a direct CUE projection over the same official fixture.
Set `WEAVER_NO_REGO_CLI` to additionally check the restricted executable's
absence/occupied path behavior and exact finding payloads.
