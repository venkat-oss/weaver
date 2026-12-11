#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
: "${WEAVER_SEMCONV_V140:?set the pinned SemConv fixture checkout}"
exec python3 - <<'PY'
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile

here = Path.cwd() / "cue-native"
cue = os.environ.get("CUE", "cue")
stock = os.environ.get("WEAVER", "weaver")
pin = "7fe537301d17919af7d7eb65b32e9be35da2c497"
repo = os.environ["WEAVER_SEMCONV_V140"]
assert subprocess.check_output([stock, "--version"]) == b"weaver 0.29.0\n"
assert subprocess.check_output([cue, "version"]).splitlines()[0] == b"cue version v0.17.1"
pins = {
    "error/registry.yaml": "2821f855ea3bc28bb6851dd4e11e51956878d991e1c7c9c781cd0fb5a2eeaa68",
    "gen-ai/registry.yaml": "bf6b1ce40229bb0ee0fbdb4e3781ba96281320f003499c7e29163c9e2279a59a",
    "jsonrpc/registry.yaml": "aebbe336bfb673109b6ef81c94113dabcce1bf314c7d247f28691c4430a06992",
    "mcp/common.yaml": "49bcadd597debc7c792336becd770ac4181496bb556581c3a8d4b78de595cc08",
    "mcp/metrics.yaml": "4f31ecfddccbd87f78240e1b5a7cc027327b4668d6d17da102c95908397e755e",
    "mcp/registry.yaml": "b5afce89a9155d174cedad7596682b7d8ad6fee6a70e3003e6dcf4158c598649",
    "network/registry.yaml": "b35924ec66c8dec554c08c1eb932037f201b2ceb39be768f1e274a28e487ce62",
    "rpc/registry.yaml": "4f79c44ed8111dfafd822ddb5e72958a3ced92aae0508183755b528b42996452",
    "server/registry.yaml": "a31e5eae1cefaed4d94132d8530a819de88d3dc097e46a150695193e923be755",
}
signals = ["mcp/common.yaml", "mcp/metrics.yaml"]

def blocks(raw, indent):
    starts = list(re.finditer(rb"(?m)^" + b" " * indent + rb"- id: ([^ \r\n]+)\r?$", raw))
    return {m[1].decode(): raw[m.start():starts[i + 1].start() if i + 1 < len(starts) else len(raw)]
            for i, m in enumerate(starts)}

with tempfile.TemporaryDirectory() as temp:
    work = Path(temp)
    model = work / "model"
    config = work / "empty.toml"
    config.touch()
    env = {**os.environ, "NO_COLOR": "1", "CUE": cue, "GOMAXPROCS": "2"}

    def run(*argv, ok=True):
        p = subprocess.run(argv, cwd=work, env=env, capture_output=True, timeout=150)
        assert (p.returncode == 0) == ok, p
        return p

    def yaml(path, *expr):
        return json.loads(run(cue, "export", path, *expr).stdout)

    def pin_read(name):
        return run("git", "-C", repo, "show", f"{pin}:model/{name}").stdout

    def store(name, data):
        assert hashlib.sha256(data).hexdigest() == pins[name], name
        path = model / name
        path.parent.mkdir(exist_ok=True, parents=True)
        path.write_bytes(data)
        return path

    paths = {name: store(name, pin_read(name)) for name in signals}
    needed = {a["ref"] for path in paths.values() for g in yaml(path)["groups"]
              for a in g.get("attributes", [])}
    assert len(needed) == 14
    found = set()
    for name in pins.keys() - set(signals):
        retained = []
        for group in blocks(pin_read(name), 2).values():
            raw_entries = blocks(group, 6)
            keys = [k for k in raw_entries if k in needed]
            if keys:
                assert not found.intersection(keys)
                found.update(keys)
                header = group[:group.index(next(iter(raw_entries.values())))]
                retained.append(header + b"".join(raw_entries[k] for k in keys))
        paths[name] = store(name, b"groups:\n" + b"".join(retained))
    assert found == needed
    (model/"manifest.yaml").write_text("file_format: definition_manifest/2.0\n"
                                      "schema_url: https://example.test/helper/1.0.0\n"
                                      "stability: development\n")
    publication = work / "publication.cue"
    publication.write_text('package registry\npublication: {schema_url:"https://example.test/helper/1.0.0", stability:"development"}\n')
    base = [stock, "--quiet", "--config", config, "registry"]
    expected_v1 = json.loads(run(*base, "resolve", "--v2=false", "--skip-policies",
                                 "-r", model, "-f", "json").stdout)
    oracle = work/"stock"
    run(*base, "package", "--v2", "--skip-policies", "-r", model,
        "--resolved-registry-uri", "resolved.yaml", "-o", oracle)
    resolved = work/"native.cue"
    ordered = [paths[k] for k in sorted(paths)]
    resolved.write_bytes(run(here/"import-mixed.sh", "--with-sources", *ordered).stdout)
    assert yaml(resolved, "-e", "mixedInputSources") == [
        {"path": str(path), "definition": yaml(path)} for path in ordered
    ]
    native = json.loads(run(cue, "export", here/"registry.cue", here/"package.cue",
                            resolved, publication, "-e", "publicationArtifacts").stdout)
    assert native["manifest"] == yaml(oracle/"manifest.yaml")

    def semantic(data):
        catalog = data.pop("attribute_catalog")
        data["catalog_values"] = sorted(json.dumps(row, sort_keys=True) for row in catalog)
        data["registry"]["attributes"] = [catalog[i] for i in data["registry"]["attributes"]]
        for lane in ("registry", "refinements"):
            for metric in data[lane]["metrics"]:
                for a in metric["attributes"]:
                    a["base"] = catalog[a["base"]]
        return data

    result = semantic(native["resolved"])
    assert result == semantic(yaml(oracle/"resolved.yaml"))
    key = "network.protocol.version"
    assert next(a for a in result["registry"]["attributes"] if a["key"] == key)["note"]
    for lane in ("registry", "refinements"):
        assert len(result[lane]["metrics"]) == 4
        for metric in result[lane]["metrics"]:
            expected = next(g for g in expected_v1["groups"] if g["id"] == f'metric.{metric["name"]}')
            v1_binding = next(a for a in expected["attributes"] if a["name"] == key)
            v2_binding = next(a for a in metric["attributes"] if a["base"]["key"] == key)
            assert "note" not in v1_binding and "note" not in v2_binding["base"]
            assert v1_binding["requirement_level"] == v2_binding["requirement_level"]
    # Last writer wins independently of the RPC/MCP names and requirements.
    # The original files above were never rewritten.
    def group(id, parent=None, refs=()):
        return {"id": id, "type": "attribute_group", "brief": "Local helper.",
                **({"extends": parent} if parent else {}), "attributes": list(refs)}

    def metric(id, parent):
        return {"id": f"metric.{id}", "type": "metric", "metric_name": id,
                "brief": "Local metric.", "unit": "s", "stability": "development",
                "instrument": "histogram", "extends": parent}

    definition = group("registry.demo", refs=[
        {"id": "demo.attr", "type": "string", "stability": "stable",
         "brief": "An attribute.", "note": "Canonical note."},
    ])
    clear = group("demo.clear", refs=[{"ref": "demo.attr", "note": ""}])
    inherited = group("demo.inherited", "demo.clear", [{"ref": "demo.attr", "requirement_level": "required"}])
    restored = group("demo.restored", "demo.inherited", [{"ref": "demo.attr", "note": "Authored again."}])
    side = group("demo.sibling", refs=[{"ref": "demo.attr"}])
    controls = work / "controls.yaml"
    controls.write_text(json.dumps({"groups": [definition, clear, inherited, restored, side,
        metric("demo.clear", "demo.inherited"), metric("demo.restored", "demo.restored"),
        metric("demo.sibling", "demo.sibling"),
    ]}))
    view = work / "controls.cue"
    view.write_bytes(run(here/"import-mixed.sh", "--with-sources", controls).stdout)
    projection = json.loads(run(cue, "export", here/"registry.cue", view, "-e", "resolvedRegistry.metrics").stdout)
    assert "note" not in projection["demo.clear"]["attributes"]["demo.attr"]
    assert projection["demo.clear"]["attributes"]["demo.attr"]["requirement_level"] == "required"
    assert projection["demo.restored"]["attributes"]["demo.attr"]["note"] == "Authored again."
    assert projection["demo.sibling"]["attributes"]["demo.attr"]["note"] == "Canonical note."

    # Ordinary V2 groups still treat an explicit empty note as data.
    ordinary = work / "ordinary.cue"
    ordinary.write_text("""package registry
registry: {
    attributes: "demo.attr": {type: "string", stability: "stable", brief: "Attr.", note: "Catalog note."}
    attribute_groups: later: {visibility: "internal", attributes: [{ref: "demo.attr", note: ""}]}
    metrics: "demo.count": {instrument: "counter", unit: "1", stability: "stable", brief: "Metric.",
        attribute_entries: [{ref_group: "later"}]}
}
""")
    p = json.loads(run(cue, "export", here/"registry.cue", ordinary, "-e", "resolvedRegistry").stdout)
    assert p["metrics"]["demo.count"]["attributes"]["demo.attr"]["note"] == ""
    assert p["attributes"]["local"]["demo.attr"]["note"] == "Catalog note."
    raw_v2 = work / "ordinary-v2.yaml"
    document = {
        "file_format": "definition/2",
        "attributes": [{"key": "demo.attr", "type": "string", "stability": "stable",
                         "brief": "Attr.", "note": "Catalog note."}],
        "attribute_groups": [{"id": "later", "visibility": "internal",
                              "attributes": [{"ref": "demo.attr", "note": ""}]}],
    }
    raw_v2.write_text(json.dumps(document))
    run(here/"import-v2.sh", "--signals", raw_v2)
    document["attribute_groups"][0]["legacy_clear_binding_notes"] = {"demo.attr": True}
    raw_v2.write_text(json.dumps(document))
    p = run(here/"import-v2.sh", "--signals", raw_v2, ok=False)
    assert not p.stdout and b"legacy_clear_binding_notes" in p.stderr, p
    del document["attribute_groups"][0]["legacy_clear_binding_notes"]
    document["legacy_authored_note_clears"] = {"helper": {"later": {"demo.attr": True}}}
    raw_v2.write_text(json.dumps(document))
    p = run(here/"import-v2.sh", "--signals", raw_v2, ok=False)
    assert not p.stdout and b"legacy_authored_note_clears" in p.stderr, p

    duplicate = work / "duplicate.cue"
    duplicate.write_text(ordinary.read_text()
        .replace("metrics:", 'attribute_groups: other: {visibility: "internal", attributes: [{ref: "demo.attr"}]}\n    metrics:')
        .replace('{ref_group: "later"}', '{ref_group: "later"}, {ref_group: "other"}'))
    refused = run(cue, "export", here/"registry.cue", duplicate, "-e", "resolvedRegistry", ok=False)
    assert not refused.stdout and b"duplicate attributes from included groups" in refused.stderr, refused

    # A declared but not ready source parent at the bounded expansion
    # frontier must refuse, not truncate or treat its metadata as absent.
    frontier = work / "frontier.cue"
    frontier.write_text("""package registry
registry: attribute_groups: later: {visibility: "internal", attributes: []}
frontier: (#ExpandEntries & {
    consumer: "demo.frontier", public: false, selfExcluded: false,
    entries: [{ref_group: "later"}], available: {}
}).result
""")
    refused = run(cue, "export", here/"registry.cue", frontier, "-e", "frontier", ok=False)
    assert not refused.stdout and b"more than seven inclusion edges" in refused.stderr, refused

    # At source admission an actual over-budget chain is refused before
    # building or expanding attributes, even if exactly one note is cleared.
    deep = work / "deep.yaml"
    chain = [group(f"demo.layer{i}", "demo.clear" if i == 0 else f"demo.layer{i-1}") for i in range(8)]
    deep.write_text(json.dumps({"groups":[definition, clear, *chain, metric("demo.over", "demo.layer7")]}))
    refused = run(here/"import-mixed.sh", "--with-sources", deep, ok=False)
    assert not refused.stdout and b"more than seven inclusion edges in authored note-clear lineage" in refused.stderr, refused

    # A short cycle containing a clear is still an actual graph refusal.
    cycle = work / "cycle.yaml"
    cycle.write_text(json.dumps({"groups":[definition,
        group("demo.a", "demo.b", [{"ref": "demo.attr", "note": ""}]),
        group("demo.b", "demo.a"), metric("demo.cycle", "demo.b")]}))
    refused = run(here/"import-mixed.sh", "--with-sources", cycle, ok=False)
    assert not refused.stdout and b"attribute group cycle" in refused.stderr, refused
print("Intact MCP private-helper files: complete decoded stock/native parity and exact retained authoring.")
PY
