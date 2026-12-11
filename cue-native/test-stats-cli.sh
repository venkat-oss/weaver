#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
cd "$(dirname "$0")/.."
ref=${WEAVER:-weaver}
fork=${WEAVER_CLI:-target/debug/weaver}
fixtures=cue-native/testdata
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/registry"
printf '# No overrides.\n' >"$tmp/config.toml"

stats() {
    "$fork" --quiet --config "$tmp/config.toml" registry stats --v2 "$@"
}

compare() {
    cp "$1" "$tmp/registry/model.yaml"
    shift
    for format in text json yaml jsonl mute; do
        "$ref" --quiet --config "$tmp/config.toml" registry stats --v2 -r "$tmp/registry" --format "$format" >"$tmp/stock"
        stats --format "$format" "$@" >"$tmp/native"
        case $format in
            text|mute)
                cmp "$tmp/stock" "$tmp/native"
                ;;
            *)
                ext=json
                if [ "$format" = yaml ]; then ext=yaml; fi
                cp "$tmp/native" "$tmp/native.$ext"
                cp "$tmp/stock" "$tmp/stock.$ext"
                cue import -f -p registry -l actual: "$tmp/native.$ext" -o "$tmp/actual.cue"
                cue import -f -p registry -l expected: "$tmp/stock.$ext" -o "$tmp/expected.cue"
                cue export "$fixtures/stats-cli/oracle.cue" "$tmp/actual.cue" "$tmp/expected.cue" -e parity >/dev/null
                ;;
        esac
        if [ "$format" = jsonl ]; then
            test "$(wc -l <"$tmp/native")" -eq 1
        fi
    done
}

compare "$fixtures/instruments/model.yaml" --cue-file "$fixtures/instruments/registry.cue"
compare crates/weaver_resolver/data/registry-test-v2-1-everything/registry/http.yaml \
    --cue-file "$fixtures/http/metric.cue" --cue-file "$fixtures/http/attributes.cue"

stats --format json --cue-file "$fixtures/http/attributes.cue" --cue-file "$fixtures/http/metric.cue" >"$tmp/first"
stats --format json --cue-file "$fixtures/http/metric.cue" --cue-file "$fixtures/http/attributes.cue" -o "$tmp/output"
cmp "$tmp/first" "$tmp/output/stats.json"
if stats --format json --cue-file "$fixtures/instruments/registry.cue" -o "$tmp/output" >"$tmp/err" 2>&1; then
    printf '%s\n' 'Expected stats to refuse replacing existing output' >&2
    exit 1
fi
cmp "$tmp/first" "$tmp/output/stats.json"
if stats --format mute --cue-file "$fixtures/invalid/dangling.cue" --cue-file "$fixtures/http/metric.cue" \
    --cue-file "$fixtures/http/attributes.cue" -o "$tmp/invalid" >"$tmp/out" 2>"$tmp/err"; then
    printf '%s\n' 'Mute stats must still validate the registry' >&2
    exit 1
fi
test ! -s "$tmp/out"
test ! -e "$tmp/invalid"
grep -F unknown.port "$tmp/err" >/dev/null
# The same flat YAML feeds stock and native; no pre-imported authority exists.
mkdir "$tmp/events"
cp "$fixtures/events/model.yaml" "$tmp/events/model.yaml"
cat >"$tmp/events/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://example.test/schemas/1.0.0
stability: stable
YAML
"$ref" --quiet --config "$tmp/config.toml" registry stats --v2 --format json \
    -r "$tmp/events" >"$tmp/stock-events.json"
stats --format json --cue-local-directory -r "$tmp/events" >"$tmp/native-events.json"
cue import -f -p registry -l actual: "$tmp/native-events.json" -o "$tmp/actual.cue"
cue import -f -p registry -l expected: "$tmp/stock-events.json" -o "$tmp/expected.cue"
# Stock event-name order can vary; the oracle normalizes only name-list order.
cue export "$fixtures/stats-cli/oracle.cue" "$tmp/actual.cue" "$tmp/expected.cue" -e parity >/dev/null

sed 's/ref: app.status/ref: app.absent/' "$tmp/events/model.yaml" >"$tmp/invalid-event.yaml"
mv "$tmp/invalid-event.yaml" "$tmp/events/model.yaml"
if stats --format json --cue-local-directory -r "$tmp/events" --diagnostic-format json \
    >"$tmp/invalid-event.stdout" 2>"$tmp/invalid-event.stderr"; then
    printf '%s\n' 'Expected local CUE stats to refuse a dangling reference' >&2
    exit 1
fi
test ! -s "$tmp/invalid-event.stdout"
grep -F 'app.absent' "$tmp/invalid-event.stderr" >/dev/null
printf '%s\n' 'CUE stats CLI: stock parity in text, JSON, YAML, JSONL, and mute.'
