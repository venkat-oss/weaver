# Project captured Weaver Packages diagnostics without MiniJinja or jaq

The locked Weaver Packages diagnostic template at
`40f160908195fe8042daeaddfdc6e7e2036aa986:diagnostic_templates/json`
uses jaq to delete only `.diagnostic.ansi_message` and MiniJinja to emit
compact HTML-safe JSON. `packages-compact-diagnostics.cue` reproduces
that specific projection on trusted, captured ordinary Weaver JSON
diagnostics, not arbitrary templates or filters.

For read-only local V2 checks, opt in at the existing renderer:

    weaver --quiet registry check --v2 -r ./registry \
      --diagnostic-format cue-packages-compact-json --diagnostic-stdout

You can also pass the existing `--cue-local-event-check` for its strict
event warning scope. Supported unmodified reports keep the check's
exit status, and `--diagnostic-stdout` selects the report stream.
An unsupported report fails with a bounded stderr explanation, not a
legacy fallback or partially rendered report. The fixed format is a
rendering path, not a new Rego replacement. Ordinary local checks
retain their existing registry and policy resolution behavior. The
renderer itself uses the installed CUE executable on PATH in an
offline, temporary working directory. It does not load user CUE or
template files. Alternate check inputs, matching template overrides,
coverage, non-quiet invocations and effectful commands are refused
before check dispatch. The named `--cue-policy-profile` route is
separate and cannot use this renderer. The native-only stats build
excludes the renderer entirely and retains its closed request/diagnostic
contract. Ordinary diagnostic formats are unaffected.

For the data-only lane, capture JSON with ordinary `--diagnostic-format json --diagnostic-stdout`
and no matching custom template. Preserve the command's exit status
separately; this projection does not run checks or determine their result.
To render an admitted, nonempty capture, run:

    cue export cue-native/packages-compact-diagnostics.cue captured.json \
      -l diagnostics: -e packagesCompactDiagnosticText --out text

The input contract admits up to 64 warning or policy-violation rows:
V2 missing requirement-level or unstable-definition-format warnings,
and the named finding field shape with a flat string-valued context.
It retains row order, nulls, warning severity, policy provenance and all
admitted semantic fields. Context keys are sorted, and JSON punctuation,
escape spelling and final newline match the locked renderer. Unicode
line and paragraph separators are deliberately out of scope. Unrelated
resolver errors, nested/numeric context, unknown fields and empty
streams refuse instead of dropping data or inventing an output record.
Use a trusted structured diagnostic capture, not arbitrary untrusted
JSON text; this is not a duplicate-key-aware raw JSON intake adapter.

Render to stdout and handle any destination separately, after success.
There is no output-file API here. Do not redirect directly over an
existing report: a shell opens its destination before CUE can refuse.
The ordinary diagnostic dispatcher, embedded formats, arbitrary custom
Jinja and jq support remain unchanged.

Run the pinned real stock/fixture comparison with:

    python3 cue-native/qualify-packages-compact-diagnostics.py \
      "$PWD" /path/to/pinned-weaver-packages /path/to/pinned-weaver-and-cue-bin

Provide `WEAVER_COMPACT_DEFAULT` and `WEAVER_COMPACT_ALLOFF` together, with the two verified compiled artifacts, to also exercise actual host routing.
