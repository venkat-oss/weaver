#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
cd "$(dirname "$0")/.."
stock=${WEAVER:-weaver}
fixture=$PWD/cue-native/testdata/diff
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

render() {
    head=$1
    shift
    "$stock" --quiet registry diff --v2 -r "$head" --baseline-registry "$fixture/base" "$@"
}

# Do not assume a TTY: stock emits the escape codes to files and to stdout.
"$stock" --version | grep -E '^weaver 0\.29\.0([[:space:]]|$)' >/dev/null
render "$fixture/head" >"$tmp/default"
render "$fixture/head" --format ansi >"$tmp/ansi"
cmp "$tmp/default" "$tmp/ansi"
render "$fixture/head" --format ansi -o "$tmp/ansi-file" >"$tmp/ansi-file-stdout"
test ! -s "$tmp/ansi-file-stdout"
render "$fixture/head" --format ansi-stats >"$tmp/stats"
render "$fixture/head" --format ansi-stats -o "$tmp/stats-file" >"$tmp/stats-file-stdout"
test ! -s "$tmp/stats-file-stdout"
render "$fixture/base" --format ansi >"$tmp/identical"
render "$fixture/base" --format ansi-stats >"$tmp/identical-stats"

cp -R "$fixture/base" "$tmp/group-only"
cp "$fixture/head/manifest.yaml" "$tmp/group-only/manifest.yaml"
cat >>"$tmp/group-only/model.yaml" <<'YAML'
attribute_groups:
  - id: lab.added
    visibility: public
    brief: Added group.
    stability: stable
    attributes:
      - ref: demo.id
YAML
for format in json ansi ansi-stats; do
    render "$tmp/group-only" --format "$format" >"$tmp/group-$format"
done
if render "$fixture/head" --format unknown-oracle-format -o "$tmp/rejected" \
    >"$tmp/rejected.stdout" 2>"$tmp/rejected.stderr"; then
    echo 'Expected an unknown comparison format to fail' >&2
    exit 1
fi
grep -F 'Target `unknown-oracle-format` not found' "$tmp/rejected.stderr" >/dev/null
test ! -e "$tmp/rejected"
test ! -s "$tmp/rejected.stdout"

python3 - "$tmp" <<'PYTHON'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
def read(name):
    return (root / name).read_bytes()

def ansi(codes, text):
    return "".join(f"\x1b[{code}m" for code in codes) + text + "\x1b[0m" * len(codes)

def detail_header(head):
    return "\n" + ansi((1, 31), f"Schema Changes between `{head}` and `1.0.0`") + "\n\n"

def section(title):
    return ansi((1, 36), "List of Changes to " + title) + "\n"

def category(title, *rows):
    return ansi((32, 1), title + ":") + "\n" + "\n".join(f"  - {row}" for row in rows) + "\n\n"

def white(name):
    return ansi((97,), name)

detail = (
    detail_header("1.1.0")
    + section("Registry Attributes")
    + category("Added Registry Attributes", "Add " + white("demo.extra"), "Add " + white("demo.Zulu"))
    + section("Metrics")
    + category("Added Metrics", "Add " + white("demo.new"))
    + category("Renamed Metrics", f"Rename {white('demo.old')} to {white('demo.new')} (Note: Replaced by `demo.new`.)")
    + section("Events")
    + category("Added Events", "Add " + white("demo.event"))
    + section("Spans")
    + category("Added Spans", "Add " + white("demo.span"))
    + section("Resources")
    + category("Removed resources", white("demo.entity"))
)
assert read("ansi-file/diff.txt") == detail.encode()
assert read("ansi") == (detail + "\n").encode()
assert read("identical") == (detail_header("1.0.0") + "\n").encode()

def summary(head, counts):
    titles = ("Registry Attributes", "Metrics", "Events", "Spans", "Resources")
    labels = ("Added", "Renamed", "Obsoleted", "Uncategorized", "Removed")
    output = "\n" + ansi((1, 31), f"Summary of Schema Changes between {head} and 1.0.0") + "\n\n"
    for title, values in zip(titles, counts, strict=True):
        output += ansi((32,), title + " Changes") + "\n"
        output += "".join(f"    {label:<14}: {value}\n" for label, value in zip(labels, values, strict=True))
        output += "    \n"
    return output

stats = summary("1.1.0", [(2, 0, 0, 0, 0), (1, 1, 0, 0, 0), (1, 0, 0, 0, 0),
                          (1, 0, 0, 0, 0), (0, 0, 0, 0, 1)])
assert read("stats-file/diff.txt") == stats.encode()
assert read("stats") == (stats + "\n").encode()
assert read("identical-stats") == (summary("1.0.0", [(0,) * 5] * 5) + "\n").encode()

# Stock's format targets omit the group category, not the underlying change.
group_json = json.loads(read("group-json"))
assert group_json["changes"]["attribute_groups"] == [{"type": "added", "name": "lab.added"}]
assert all(not rows for kind, rows in group_json["changes"].items() if kind != "attribute_groups")
assert read("group-ansi") == (detail_header("1.1.0") + "\n").encode()
assert read("group-ansi-stats") == (summary("1.1.0", [(0,) * 5] * 5) + "\n").encode()
PYTHON
printf '%s\n' 'Stock v2 diff format oracle: ANSI default/detail/stats, stdout/file framing, empty and group-only diffs, and unknown-format refusal.'
