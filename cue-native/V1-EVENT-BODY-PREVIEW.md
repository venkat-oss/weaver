# Preview an authored V1 event body

```sh
weaver registry check --cue-v1-event-body-preview browser-events.yaml
```

This explicit check-only mode prints a private JSON receipt with the typed
authored source and the loss it would incur in a V2 package. The
`browser.web_vital` fixture still emits its original singleton /1 receipt.
The original SemConv V1.40 GenAI deprecated event document is the bounded
multi-event case:

```sh
weaver registry check --cue-v1-event-body-preview model/gen-ai/deprecated/events-deprecated.yaml
```

That /2 receipt retains the helper and all five named events in authored
order. It keeps nested maps, map arrays, string enum members, typed examples,
and the V1 literal `undefined` without coercion. Each loss record points to
the exact body within the single typed source document, reports
`publication_refused`, and has no reverse mapping from V2. This checks
authored syntax and types, not dependency resolution or rollout. Arbitrary
multi-event inputs and deeper body shapes are not admitted.

The same strict YAML staging used by local directory checks rejects
duplicate keys; a prefix cannot substitute for a missing V1 event name when
a body is present. On success, the loss disposition is still
`publication_refused`. A success status means the preview was produced,
not that the source can be published losslessly. The explicit CUE mixed
importer and V1-directory stage refuse correctly typed V1 event bodies
before exporting a V2 projection, even when source retention is requested.
An Azure body can therefore be refused at its source path and `/groups/N/body`
pointer even though it is outside the preview allowlist. Malformed inputs
fail structural validation before that loss diagnostic. These checks do
not change stock default ingestion. The receipt is not a migration
authorization or package input; it contains original authored content and
should not be shared as an artifact by mistake.
