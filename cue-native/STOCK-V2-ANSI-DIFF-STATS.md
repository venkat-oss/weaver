# Builtin V2 ANSI diff summary without MiniJinja

In a build without `legacy-jinja`, the stock-style command
`weaver registry diff --v2 -r HEAD --baseline-registry BASE --format ansi-stats`
can render the resolved comparison using CUE. This changes presentation,
not registry loading or comparison. It reuses the same CUE summary
renderer as canonical `--cue-file` diff and does not require or load a
template. CUE must be on PATH; its module registry is disabled for this
renderer. The legacy-Jinja build's behavior is unchanged.

The restricted route is for the exact builtin format and default templates
path, with no local `diff_templates/ansi-stats` directory (or matching path).
Custom paths and local overrides are refused, not ignored. Default
ordinary `ansi`, V1 summary, and custom or other template formats do not
gain CUE fallbacks. This does not retire MiniJinja or arbitrary legacy
renderers.

Success writes the same report as stock, with one console newline not
present in `-o DIRECTORY/diff.txt`. As in stock, successful file output
can replace a prior report. Missing or invalid sources and rendering
errors occur before report creation or replacement. Use
`qualify-engine-free-diff.sh` with separate default and restricted fork
binaries and pinned stock Weaver to check the actual commands, streams and
files. The mixed and empty summary fixtures preserve the existing
comparison data rather than using stock output as input.
