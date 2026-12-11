# Opt-in MCP advice with a frozen CUE decision plan

The Linux CLI exposes this bounded mode explicitly; it is not a drop-in
replacement for legacy live checks. Use one or more standalone CUE model
files, a separate local CUE policy, and optionally a JSON denylist:

```sh
weaver registry mcp --cue-file registry.cue --cue-file publication.cue \
    --cue-advice-policy-file advice.cue --cue-advice-data-file denylist.json
```

The denylist is one object such as `{"attributes":["example.blocked"]}`.
The ordinary CUE browse-only mode still requires no advice files.

## Startup (one registry, one policy, one plan)

- Only an explicit CUE MCP route with one operator-supplied local CUE policy
  and optional local JSON denylist can select this mode. Do not accept the
  legacy advice paths/globs/preprocessor, generic on-the-fly registry loading,
  hot reload, or advice from a configured default. The ordinary read-only
  CUE route and the existing Rego service keep their old behavior.
- Reuse the immutable private CueRegistry snapshot for browse publication and
  startup advice. Isolate policy evaluation offline with no canonical files
  mounted as inputs. Accept only its concrete mcpAdvicePolicy object.
  Validate optional data as one closed, no-duplicate JSON object (missing
  means empty denylist), copied at startup. Use bounded regular local files,
  not remote lookups. On Linux the final component is opened without
  following symlinks, checked as regular, and read through its held inode.
- Export mcpExactAdvicePlan from the same canonical snapshot that feeds
  ForgeResolvedRegistry. Read its strict typed decision entries, exact
  key grammar, limits, and fallback descriptor into immutable memory.
  There is no need to give a running service access to CUE, policy files,
  data files, Rego, jq, shell processes, or lazy registry loaders.
- The CUE contract has a maximum cohort of 4,096 public attributes, only
  stable non-deprecated string definitions, and a dependency-free closure.
  Policy has at most 64 fixed rules and 64 denylist keys with no overlap.
  This is explicitly not a general advice planner.

## Transport

Advertise only the existing browse tools and a separate
cue_live_check tool on the opted-in service. Do not route to the legacy
live_check handler: its deserializer accepts Full by default, queryable
fields/samples outside the contract, and per-request legacy Rego setup.
Particularly do not advertise load_registry on the native service or
provide it a registry loader. Use the profile in server instructions
and tool-list source-of-truth checks. The distinct tool name keeps clients
from assuming the legacy looser request contract.

Use closed serde structs at every request level, with explicit
findings_only and 1–64 standalone string attributes. Enforce the startup
name pattern and Unicode scalar limits, then process original occurrences
in order. Reject the complete request as a tool error on an unsupported
shape/path/field or invalid value, with no partial report. The runtime
transport needs only a table lookup; for an unlisted name use the plan's
missing-attribute ID, level, prefix and suffix. It must not reevaluate
rules or reconstruct a registry map from another source. Unknown but
syntactically allowed names are ordinary missing_attribute findings, not
unsupported request types. No find-results can ask the server to apply
files or modify/report any unrelated machine state.

## Qualification

The stock oracle now checks the plan-based transport model and direct CUE
report independently against actual stock's policy-only and policy+data
MCP calls. It adds known and unknown controls, duplicate sample ordering,
typed context, wrong output and non-string samples, extra path fields,
and invalid policy/denylist startup. No CUE process is used by the test
adapter after receiving the startup plan.

The built-stdio regression tests compare two valid plans against pinned
stock, verify that replacing the denylist changes only the next process,
and refuse unsupported startup inputs before an initialization frame.
It checks the native and legacy tool boundaries, one invalid request
followed by a valid report, and zero warm CUE invocations. These contracts
do not qualify arbitrary Rego rules, live OTLP receivers, or default
legacy-engine retirement.
