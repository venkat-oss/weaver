# Builtin V2 text statistics without MiniJinja

In a Weaver build without `legacy-jinja`, an ordinary V2 registry
(`registry stats --v2 -r REGISTRY`) uses the CUE text renderer when
the default text format and template location are selected and there is no
local `stats_templates/text` override. It consumes the same versioned
resolved statistics structure as the stock JSON renderer. This replaces
presentation only; resolving the selected registry and computing its counts
are unchanged. The CUE executable must be on PATH. The renderer does not
fetch CUE modules or read its own registry source.

The output matches stock text, including the newline on stdout and no extra
newline in `-o DIRECTORY/stats.txt`. Successful file output can replace a
previous report as stock does. A source or rendering failure occurs before
creating or replacing a report. The legacy-Jinja build still uses its
existing path; custom templates, V1 text, and other unsupported template
formats still refuse in the restricted build. Structured stats and the
explicit canonical `--cue-file` path are unchanged.

Run `cue-native/qualify-engine-free-stats.sh` with `WEAVER` set to the
pinned stock executable and `WEAVER_LEGACY_CLI` and `WEAVER_ENGINE_FREE_CLI`
pointing to separately built fork binaries. The stock-only mode additionally
checks CUE projection bytes against stock, but does not qualify the restricted
CLI. The fixtures exercise events, equal-count instrument ordering, and an
HTTP registry, in addition to the existing structured and override controls.
