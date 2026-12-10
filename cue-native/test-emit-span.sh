#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
cue_bin=${CUE:-cue}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/source"
: >"$tmp/config.toml"
url=https://example.com/span-emit/1.0.0
printf 'file_format: definition_manifest/2.0\nschema_url: %s\nstability: stable\n' "$url" >"$tmp/source/manifest.yaml"
model=cue-native/testdata/span-refinements/model.yaml
cp "$model" "$tmp/source/model.yaml"
"$cue_bin" export cue-native/registry.cue cue-native/import-v2.cue "$model" -l source: -e registry >"$tmp/model.json"
"$cue_bin" import -p registry -l registry: "$tmp/model.json" -o "$tmp/model.cue"
printf '\npublication: schema_url: "%s"\n' "$url" >>"$tmp/model.cue"

emit() {
    bin=$1
    sampler=$2
    shift 2
    OTEL_TRACES_SAMPLER="$sampler" "$bin" --quiet --config "$tmp/config.toml" \
        registry emit --v2 --stdout --skip-policies "$@"
}
emit "$stock" always_on -r "$tmp/source" >"$tmp/stock" 2>"$tmp/stock.diagnostics"
emit "$native" always_on --cue-file "$tmp/model.cue" >"$tmp/native"
emit "$stock" always_off -r "$tmp/source" >"$tmp/stock-unsampled" 2>"$tmp/stock-unsampled.diagnostics"
emit "$native" always_off --cue-file "$tmp/model.cue" >"$tmp/native-unsampled"
test ! -s "$tmp/stock-unsampled"
test ! -s "$tmp/native-unsampled"

python3 - "$tmp" "$url" <<'PY'
import re
import sys
from pathlib import Path

root = Path(sys.argv[1])
for case, origin in (("stock", str(root / "source")), ("native", sys.argv[2])):
    output = (root / case).read_text()
    spans = {}
    for block in re.split(r"(?m)^Span #[0-9]+$", output)[1:]:
        fields = dict(re.findall(r"(?m)^\t([A-Za-z]+)\s+: (.+)$", block))
        attributes = dict(re.findall(r"(?m)^\t\t ->  ([^:]+): (.+)$", block))
        assert fields["Name"] not in spans, output
        spans[fields["Name"]] = (fields, attributes)
    # Neither refinements nor the runtime name template produce child spans.
    assert set(spans) == {"otel.weaver.emit", "lab.peer", "lab.request"}, output
    parent, parent_attrs = spans["otel.weaver.emit"]
    assert parent["Kind"] == "Internal"
    assert parent["ParentSpanId"] == "None (root span)"
    assert parent_attrs == {"otel.weaver.registry_path": f'String(Owned("{origin}"))'}, parent_attrs
    assert re.fullmatch(r"[0-9a-f]{32}", parent["TraceId"]) and int(parent["TraceId"], 16)
    ids = {fields["SpanId"] for fields, _ in spans.values()}
    assert len(ids) == 3 and all(re.fullmatch(r"[0-9a-f]{16}", identifier) and int(identifier, 16)
                                 for identifier in ids), output
    for child_name, kind, expected in (
        ("lab.peer", "Client", {}),
        ("lab.request", "Server", {"lab.route": 'String(Owned("root"))',
                                    "lab.service": 'String(Static("value"))'}),
    ):
        child, attributes = spans[child_name]
        assert child["Kind"] == kind
        assert child["TraceId"] == parent["TraceId"]
        assert child["ParentSpanId"] == parent["SpanId"]
        assert attributes == expected, (case, child, attributes)
    assert "Links:" not in output
PY
