# Preview an authored V1 event body

```sh
weaver registry check --cue-v1-event-body-preview browser-events.yaml
```

This explicit check-only mode prints a private JSON receipt with the typed
authored event and the loss it would incur in a V2 package. It supports the
single named, map-bodied V1 event shape exercised by the SemConv
`browser.web_vital` fixture: ordered enum, double, and string fields, their
typed examples, and exact requirements. It does not accept other inputs or
policy controls, derive names from prefixes, publish, or provide a V2
event body.

The same strict YAML staging used by local directory checks rejects
duplicate keys; a prefix cannot substitute for a missing V1 event name when
a body is present. On success, `projection_loss.disposition` is still
`publication_refused`. A success status means the preview was produced,
not that the source can be published losslessly. The default importer and
package behavior remain unchanged. The receipt is not a migration
authorization or package input; it contains original authored content and
should not be shared as an artifact by mistake.
