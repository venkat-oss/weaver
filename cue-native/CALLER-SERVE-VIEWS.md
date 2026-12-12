# Startup-defined CUE browse views

`weaver serve --cue-file registry.cue --skip-policies --cue-view-file views.cue`
makes named, read-only projections available on the existing loopback browse
route. You can use a supported CUE registry policy instead of skipping
registry policies. All the existing CUE serve source and policy guards apply.

```cue
package view
views: "stable-events": {
    source: "event-summary"
    stability: "stable"
}
views: "stable-counters": {
    source: "metric-inventory"
    instrument: "counter"
    stability: "stable"
}
```

The event contract selects the base event-summary rows with one exact
stability (`stable` or `development`). Check the resulting view with
`GET /api/v1/registry/projection/stable-events`. Name and stability are the
only response fields, in the existing canonical name order. This endpoint
does not interpret query parameters or expressions. The metric contract
selects base metric inventory rows by one instrument (`counter`,
`updowncounter`, `gauge` or `histogram`) and one stability. Fetch it with
`GET /api/v1/registry/projection/stable-counters`. The response is always
an array, including zero or one result. Rows are ordered by name and
contain instrument, name, required attribute keys, stability and unit.
Required keys are ordered, and do not include conditionally required keys.

Use `source: "span-summary"` with one base span kind (`internal`,
`client`, `server`, `producer`, or `consumer`) and one stability. The
array contains kind, stability and type, ordered by type. Refinements,
span-name templates, attributes and other span details are not included.

Use `source: "entity-identity-summary"` with one stability to list local
base entities in type order, excluding definitions marked
`dependency_resolution.exclude: true`. The array contains type,
stability, and sorted identity attribute keys only. It does not return
attribute values, descriptions, or refinements. More than 32 identity
keys on any selected row refuses startup.

Use `source: "attribute-key-inventory"` with one top-level namespace and
one stability. For example, this lists stable `http.*` attribute keys:

```cue
package view
views: "stable-http-keys": {
    source: "attribute-key-inventory"
    namespace: "http"
    stability: "stable"
}
```

`GET /api/v1/registry/projection/stable-http-keys` returns an array of
`key` and `stability` rows sorted by key. It selects local definitions only,
omits definitions marked `dependency_resolution.exclude: true`, and does
not return types, descriptions, examples or annotations. The namespace is
one lowercase ASCII segment (a letter followed by up to 31 letters,
digits, or underscores), not a regex or wildcard. The separator is
literal: `http` matches `http.request.method` but not `https.example` or
a bare key named `http`.

Use `source: "event-required-keys"` with one namespace segment and one
stability to discover the attribute keys every occurrence of a local base
event requires. It returns sorted `name`, sorted `required_attributes`,
and `stability` rows. Namespace matching uses the same literal dot
boundary as attribute inventory. Excluded events, refinements,
conditionally required or recommended attributes, and attribute values
are not returned. More than 32 required keys on any selected event fails
startup; no rows are truncated.

Use `source: "span-sampling-keys"` with one span kind and one stability
to find the attribute keys that a local base span marks
`sampling_relevant: true`. This is useful when deciding which attributes
to include at span creation for sampling. The sorted array contains only
`kind`, `sampling_keys`, `stability`, and `type`. Explicit false and
omitted sampling flags do not select a key, regardless of its
requirement level. Spans without selected keys have an empty array.
The view includes no refinements, values, or annotations. More than
32 sampling keys on any selected span refuses startup.

Use `source: "metrics-requiring-attribute"` with one literal
`attribute_key` and one stability to find the local metrics that require
that key across instruments. It returns `instrument`, `name`,
`stability`, and `unit` in name order. Only unconditional required
bindings match; recommended and conditional bindings, private
definitions, and refinements do not. Keys use lowercase ASCII attribute
segments separated by literal dots, at most 256 characters. An unknown
key returns an empty array, not an error or wildcard match.

Configured views are not arbitrary
jq, and the existing jq endpoint still refuses requests in CUE serve.

At startup Weaver reads one regular local .cue view file of at most 32 KiB
and exports the entire visible configuration in isolation. No CUE module
registry is used for this configured-view mode, including canonical model,
policy and view evaluation. The user file does not share the registry
evaluation scope; only its validated data is attached to the same frozen
snapshot after canonical policy checks. Use 1–8 distinct lowercase key
names of up to 48 characters, excluding builtin view names. View results
must fit 50 rows and 16 KiB compact JSON each, and 64 KiB total. Over-limit
or malformed inputs stop startup; nothing is truncated or refreshed at
request time. HTTP handlers use precomputed immutable response bytes.

The three built-in projections, legacy jq behavior, other CLI modes, and
existing CUE browse without a configured view file are unchanged. The
variable names are deployment-specific and are not individual OpenAPI
operations. Run `test-serve-cli.sh` with stock and the separately built
default/all-off candidate for runtime HTTP tests; direct CUE comparisons
alone do not qualify the compiled route.

### Discover configured views

`GET /api/v1/registry/projection` returns a JSON array containing only the
configured names in sorted order. It is advertised in OpenAPI and served
only when a view file was successfully loaded at startup. It never lists
built-ins or exposes input paths, selectors or response bodies. It accepts
no query parameters and does not evaluate CUE. Its snapshot header is the
same as the named views; there is no individual view ID. Legacy and plain
CUE browse are unchanged.

### Browse snapshot readback

A configured-view success identifies the exact configured name in
`Weaver-View-Id` and its startup browse export in
`Weaver-Browse-Snapshot-Sha256`. In configured mode the existing
`schema-url` projection returns the same digest header alongside the
exact schema URL as JSON; it does not identify itself as a configured
view. No conditional HTTP caching or ETag behavior is added.

The digest covers the ASCII prefix `weaver:serve-browse-json:v1`, one
newline, and the exact JSON bytes from the startup CUE
`serveBrowseSnapshot` export, including the resolved wire registry and
its built-in projections. It requires no additional registry export.
Compute the comparison value using the same trusted input snapshot and
pinned CUE/export format. Matching headers from two requests alone do
not authenticate the server. The digest does not identify values absent
from the browse export, the caller's selector, or its exact body bytes.

For the attribute inventory differential, run
`python3 cue-native/testdata/serve-oracle/verify-attribute-inventory.py STOCK CUE`.
After building, repeat with `--candidate CANDIDATE --same-role-predecessor PRIOR`
for each ordinary default/all-off profile to exercise the actual HTTP route.
