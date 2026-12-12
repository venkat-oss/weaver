# Plan a bounded OTLP metric rename offline
Use CUE 0.18.0 and two local JSON files. This command reads data only and emits
one JSON plan on stdout. It does not connect to a receiver, apply a change,
write files, or fetch schema URLs. The three standalone planner files declare
native CUE 0.18.0 language semantics; this does not change other Weaver CUE
commands or their language settings.

```sh
CUE_REGISTRY=none cue export cue-native/otlp-schema-plan.cue \
  batch.json map.json -e otlpSchemaContextPlanJSON --out text
```

`map.json` is an explicit application-owned map, not an OpenTelemetry schema document:

```json
{
  "otlpMapping": {
    "version": "otlp-metric-name-map/v1",
    "scopes": {
      "https://example.org/metrics/1.2.3": {
        "target_schema_url": "https://example.org/metrics/2.0.0",
        "metric_names": {"queue.wait": "queue.delay"}
      }
    }
  }
}
```

`batch.json` is a normalized input, not OTLP wire JSON or protobuf:

```json
{
  "otlpContextInput": {
    "resource_metrics": [{
      "schema_url": "https://example.org/resource/1.0.0",
      "resource": {"attributes": [{"name": "service.name", "type": "string", "value": "scheduler"}]},
      "scope_metrics": [{
        "schema_url": "https://example.org/metrics/1.2.3",
        "metrics": [{
          "name": "queue.wait", "unit": "ms",
          "point": {
            "end_time_unix_nano": 1730000000100000001,
            "value": {"kind": "as_int", "data": 9007199254740993}
          }
        }]
      }]
    }]
  }
}
```

The plan keeps resource and scope groups and metric rows in order, with zero-based
ordinals. The resource schema URL is preserved and never picks a mapping. An
absent scope object is allowed only with a mapped, explicit scope schema URL.
The plan retains the source URL/name and adds the target URL/name. Units,
timestamps and signed int64 values are unchanged. Use an integer-safe JSON
reader: a reader that coerces values to binary floating point may round them.

The bounded v1 contract accepts up to four resource groups, eight scopes per
resource, eight one-point signed-integer metrics per scope, 16 string/int
attributes per resource/scope, eight schema routes, and 16 source names per
route. URL tokens are restricted to HTTPS URLs ending in a numeric
major.minor.patch path. This checks the declared mapping; it does not infer
SemVer order, schema content, compatibility, reverse mappings or rollback.
Unknown/empty scope URLs, unmapped names, a malformed map, duplicate target
names within a route, unsupported shapes, and loss-prone numeric input refuse
the entire plan with no stdout. A target URL must differ from its source.
Do not pre-create a final output file with shell redirection if a no-clobber
workflow is needed; capture stdout separately and publish only on exit 0.

## Optional canonical ProtoJSON ingress

Use both CUE files to accept the bounded OTLP/HTTP ProtoJSON metric shape
instead of normalized data. Place the request object under the
`otlpProtoJSON` key (not `otlpContextInput`). Use the same separate map:

```sh
CUE_REGISTRY=none cue export cue-native/otlp-schema-plan.cue \
  cue-native/otlp-schema-plan-protojson.cue proto-batch.json map.json \
  -e otlpSchemaContextPlanJSON --out text
```

```json
{
  "otlpProtoJSON": {
    "resourceMetrics": [{
      "schemaUrl": "https://example.org/resource/1.0.0",
      "resource": {"attributes": []},
      "scopeMetrics": [{
        "schemaUrl": "https://example.org/metrics/1.2.3",
        "metrics": [{
          "name": "queue.wait",
          "unit": "ms",
          "gauge": {
            "dataPoints": [{
              "timeUnixNano": "1730000000100000001",
              "asInt": "9007199254740993"
            }]
          }
        }]
      }]
    }]
  }
}
```

This ingress is stricter than an OTLP receiver: only lower-camel-case fields
shown here, one point per gauge, and string or integer resource/scope
attributes (`key`, `value.stringValue` or `value.intValue`). When present,
`scope` requires `name`, `version`, `attributes` and
`droppedAttributesCount`. All 64-bit numbers must be quoted canonical
decimal, with no leading zeroes, plus sign, exponent or negative zero.
Bare numbers are refused here even if small; a sender may already have
rounded a large value through a binary64 JSON intermediary. The original
normalized entry remains unchanged and accepts exact integer literals.
CUE parses quoted decimals directly to exact integers, checks signed/unsigned
64-bit bounds, then uses the same normalized planner. No binary protobuf
parser, transport listener, or live migration is introduced.

## Check a rollback candidate against post-rollout data

Use the optional inverse adapter with **data written after rollout**, not a
copy of the pre-rollout batch. For example, the published OpenTelemetry
1.40.0 schema renames `system.memory.shared` from 1.39.0 to
`system.memory.linux.shared` in 1.40.0. Both declarations use bytes (`By`).

```sh
python3 cue-native/plan-otlp-schema-reverse.py post-rollout.json rollback-map.json
```

Use the normalized input shape above. The observed scope should carry the
**new** schema URL and metric name. Place the original forward map in
`otlpForwardMapping` and explicitly declare the unchanged unit for each
included old metric in the inverse policy:

```json
{
  "otlpForwardMapping": {
    "version": "otlp-metric-name-map/v1",
    "scopes": {
      "https://opentelemetry.io/schemas/1.39.0": {
        "target_schema_url": "https://opentelemetry.io/schemas/1.40.0",
        "metric_names": {"system.memory.shared": "system.memory.linux.shared"}
      }
    }
  },
  "otlpInversePolicy": {
    "version": "otlp-metric-name-inverse-policy/v1",
    "source_units": {
      "https://opentelemetry.io/schemas/1.39.0": {"system.memory.shared": "By"}
    }
  }
}
```

The command emits an inverse **plan** only if every target schema uniquely
identifies its original scope schema, every observed metric is in the image
of that map, and its unit equals the reviewed source unit. The planner
refuses nonempty/dropped scope attributes because this mapping knows only
metric names, not how to interpret those attributes under the old schema.
Resource metadata and its separate URL are left intact; point values and
nanoseconds are unchanged. An ambiguous map with two source schemas
converging on one target can still be used for rollout but is **forward-only**
here. A new post-rollout metric outside the declared map also prevents an
inverse for the whole batch; no bytes are emitted.

The inverse policy is a caller-supplied assertion that the selected change
is name-only. The planner does not infer semantic equivalence from equal
units, prove compatibility for unseen records, fetch schema URLs, or execute
a rollback.

For external JSON files, use the Python 3.11+ ingress command shown above.
It rejects repeated object keys at any depth (including JSON-escaped aliases),
unknown top-level fields, non-integer numeric tokens, and inputs larger than
512 KiB per file before it runs CUE. This is intentional: CUE can unify
repeated object labels when given source files directly. Use the CUE
expression directly only with trusted data already checked for duplicate keys.
An optional `--protojson` flag uses the same canonical quoted-64-bit gauge
input described above. The numeric parsing guard does not change the existing
forward commands.

An explicitly reviewed same-name entry can carry an unchanged metric between
the declared schema URLs. A matching name under a different scope schema is
not enough. Conversely, a different semantic signal with exactly the same
schema URL, name and unit cannot be distinguished by a name-only map: the
operator is responsible for choosing trustworthy post-rollout inputs.
