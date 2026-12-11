# Builtin text statistics without MiniJinja

In a Weaver build without `legacy-jinja`, ordinary V1 and V2 registries
(`registry stats --v2=false -r REGISTRY` and `registry stats --v2 -r REGISTRY`)
use the matching CUE text renderer when
the default text format and template location are selected and there is no
local `stats_templates/text` override. It consumes the same versioned
resolved statistics structure as the stock JSON renderer. This replaces
presentation only; resolving the selected registry and computing its counts
are unchanged. The CUE executable must be on PATH. The renderer does not
fetch CUE modules or read its own registry source.

The output matches stock text. Stdout adds one newline to the rendered
report; `-o DIRECTORY/stats.txt` does not add that newline. A V1 report
itself ends in a newline, which the file retains. Successful file output can replace a
previous report as stock does. A source or rendering failure occurs before
creating or replacing a report. The legacy-Jinja build still uses its
existing path; custom templates and other unsupported template formats
still refuse in the restricted build. Structured stats and the
explicit canonical `--cue-file` path are unchanged.

Run `cue-native/qualify-engine-free-stats.sh` with `WEAVER` set to the
pinned stock executable and `WEAVER_LEGACY_CLI` and `WEAVER_ENGINE_FREE_CLI`
pointing to separately built fork binaries. The stock-only mode additionally
checks CUE projection bytes against stock, but does not qualify the restricted
CLI. The V2 fixtures exercise events, equal-count instrument ordering,
and an HTTP registry. V1 fixtures include an empty registry and the
untouched metrics, extends, and annotations inputs. Set
`WEAVER_SEMCONV_V140` to the pinned v1.40.0 checkout to test its entire
original V1 model at the same entry point. Structured and template-override
controls remain in the same suite.
