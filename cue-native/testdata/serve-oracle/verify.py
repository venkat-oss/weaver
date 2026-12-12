#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Compare stock and CUE-backed registry browse over loopback HTTP."""
import hashlib
import json
import os
from pathlib import Path
import re
import socket
import subprocess
import sys
import tempfile
import time
from urllib.error import HTTPError, URLError
from urllib.parse import urlencode
from urllib.request import ProxyHandler, Request, build_opener

repo = Path(sys.argv[1]).resolve()
stock = os.environ.get("WEAVER", "weaver")
native = os.environ.get("WEAVER_CLI", "target/debug/weaver")
opener = build_opener(ProxyHandler({}))
schema_url = "https://example.test/serve/1.0.0"
fixture = repo / "cue-native/testdata/events"
metrics = Path(__file__).resolve().parent


def args_for(binary, cfg, *args):
    return [binary, "--config", cfg, "serve", *args]


named_selectors = {
    "stable-counters": ("counter", "stable", ["app.alpha", "app.requests"]),
    "stable-gauges": ("gauge", "stable", []),
    "development-gauges": ("gauge", "development", ["app.throughput"]),
}

named_span_selectors = {
    "stable-server-spans": ("server", "stable", ["http.alpha", "http.example"]),
    "stable-client-spans": ("client", "stable", []),
    "development-internal-spans": ("internal", "development", ["internal.task"]),
}
named_entity_selectors = {
    "stable-entity-identities": ("entity-identity-summary", "stable", ["host", "service"]),
}
all_selectors = {**named_selectors, **named_span_selectors, **named_entity_selectors}


def entity_query(stability):
    return (f'.registry.entities[] | select(.stability == "{stability}" '
            'and .annotations.dependency_resolution.exclude != true) | '
            '{identity_keys: (.identity | map(.key) | sort), stability, type}')


def span_query(kind, stability):
    return (f'.registry.spans[] | select(.stability == "{stability}" and .kind == "{kind}") | '
            '{kind, stability, type}')


def metric_query(instrument, stability):
    return (f'.registry.metrics[] | select(.stability == "{stability}" and .instrument == "{instrument}") | '
            '{name, instrument, unit, stability, required_attributes: ((.attributes // []) | '
            'map(select(.requirement_level == "required") | .key) | sort)}')

def filter_url(filter_text):
    return "/api/v1/registry/filter?" + urlencode({"filter": filter_text})

# Pass raw request-target variants, not URL-encoded values from a parsed dict.
# These should all be rejected before the same immutable named/catalog bytes
# are selected; unknown parameter names must not bypass the opt-in boundary.
refused_queries = (
    "?filter=.",
    "?filter=.&filter=%2E",
    "?%66ilter=%2E",
    "?unused=sentinel%20value",
    "?filter",
)
refusal_body = {"error": "Configured CUE views do not accept query parameters"}
restart_name = "zz-restart-only"
restart_view_document = ('package view\nviews: ' + json.dumps({
    restart_name: {"source": "event-summary", "stability": "stable"},
}) + '\n')


def browse(root, args, use_cue, disabled_build=False, caller_view=None, named_oracle=None,
           restart=False, surface=None):
    # Native prints its actual listener address; pinned stock needs a concrete port.
    if use_cue:
        address = "127.0.0.1:0"
    else:
        with socket.socket() as locator:
            locator.bind(("127.0.0.1", 0))
            address = f"127.0.0.1:{locator.getsockname()[1]}"
    base = "http://" + address
    logfile = root / ("native.log" if use_cue else "stock.log")

    def request(path, *, expected=200, method="GET", raw=False, receipt=None, media=None, capture=None):
        try:
            response = opener.open(Request(base + path, method=method), timeout=2)
        except HTTPError as e:
            response = e
        with response:
            accepted = (expected,) if isinstance(expected, int) else expected
            assert response.status in accepted, (path, response.status, accepted)
            if media is not None:
                media.append(response.headers.get("Content-Type", ""))
            body = response.read()
            if capture is not None:
                capture.append((response.status, response.headers.get("Content-Type"), body))
            if receipt is not None:
                observed_headers = (response.headers.get("Weaver-View-Id"),
                                    response.headers.get("Weaver-Browse-Snapshot-Sha256"))
                receipt.append(observed_headers)
            if raw:
                assert response.headers.get("Content-Type") == "application/json"
                return body
            if response.headers.get("Content-Type", "").startswith("application/json"):
                return json.loads(body)
            return body

    with logfile.open("wb") as capture:
        proc = subprocess.Popen([*args, "--bind", address], cwd=repo, stdout=capture,
                                stderr=subprocess.STDOUT)
        try:
            deadline = time.monotonic() + 15
            while True:
                log = logfile.read_text(encoding="utf-8", errors="replace")
                found = re.search(r"HTTP server listening on (127\.0\.0\.1:[0-9]+)", log)
                if use_cue and found:
                    base = "http://" + found.group(1)
                try:
                    if not use_cue or found:
                        request("/health")
                        break
                except URLError:
                    pass
                if proc.poll() is not None or time.monotonic() >= deadline:
                    raise AssertionError(log)
                time.sleep(0.05)

            projection = "/api/v1/registry/projection"
            if restart:
                receipts = []
                assert request(projection, raw=True, receipt=receipts) == json.dumps(
                    [restart_name], separators=(",", ":")).encode()
                listing_id, digest = receipts[0]
                assert listing_id is None and re.fullmatch(r"[a-f0-9]{64}", digest)
                assert request(projection + "/schema-url", receipt=receipts) == schema_url
                assert request(projection + "/" + restart_name, raw=True, receipt=receipts) == (
                    b'[{"name":"app.completed","stability":"stable"}]')
                assert request(projection + "/stable-events", expected=404, receipt=receipts) == {
                    "error": "Unknown CUE registry projection"}
                assert receipts == [(None, digest), (None, digest),
                                    (restart_name, digest), (None, None)]
                return

            stats = request("/api/v1/registry/stats")
            assert stats["schema_url"] == schema_url
            assert stats["version"] == "v2"
            assert stats["registry"]["attributes"]["attribute_count"] == 2
            assert stats["registry"]["events"]["common"]["count"] == 2
            events = stats["registry"]["events"]["event_names"]
            stats["registry"]["events"]["event_names"] = sorted(events)
            metric_stats = stats["registry"]["metrics"]
            metric_stats["metric_names"] = sorted(metric_stats["metric_names"])
            entity_stats = stats["registry"]["entities"]
            entity_stats["entity_types"] = sorted(entity_stats["entity_types"])

            attribute = request("/api/v1/registry/attribute/app.status")
            assert attribute["examples"] == ["succeeded", "failed"]
            event = request("/api/v1/registry/event/app.completed")
            binding, = event["attributes"]
            assert binding["key"] == "app.status" and binding["examples"] == "succeeded"
            assert binding["requirement_level"] == "required"

            page = request("/api/v1/registry/search?type=event&sort=name&limit=1&offset=1")
            assert (page["total"], page["count"], page["offset"]) == (2, 1, 1)
            assert page["results"][0]["name"] == "app.started"
            filtered = request("/api/v1/registry/search?q=app&type=event&stability=stable")
            assert [row["name"] for row in filtered["results"]] == ["app.completed"]
            assert request("/api/v1/registry/event/app.missing", expected=404) == {
                "error": "Event not found", "name": "app.missing"}
            assert request("/api/v1/registry/event/app.completed", expected=405, method="POST") == b""

            api_response = request("/api/v1/openapi.json", raw=True)
            api = json.loads(api_response)
            jq_path = "/api/v1/registry/filter"
            jq = jq_path + "?filter=.schema_url"
            projection_doc = projection + "/{name}"
            if caller_view is None:
                assert projection not in api["paths"]
                media = []
                # Legacy, no-JQ legacy and plain CUE keep the existing SPA
                # fallback (or 404 when index assets are not bundled).
                catalog_fallback = []
                request(projection, expected=(200, 404), media=media, capture=catalog_fallback)
                assert not media[0].startswith("application/json")
                if surface is not None:
                    surface["unconfigured_catalog"] = catalog_fallback[0]
            if surface is not None:
                surface["openapi"] = api_response
            expected_summary = [
                {"name": "app.completed", "stability": "stable"},
                {"name": "app.started", "stability": "development"},
            ]
            expected_inventory = [
                {"name": "app.alpha", "instrument": "counter", "unit": "1",
                 "stability": "stable", "required_attributes": []},
                {"name": "app.duration", "instrument": "histogram", "unit": "s",
                 "stability": "stable", "required_attributes": []},
                {"name": "app.requests", "instrument": "counter", "unit": "{request}",
                 "stability": "stable", "required_attributes": ["app.region", "app.status"]},
                {"name": "app.throughput", "instrument": "gauge", "unit": "1/s",
                 "stability": "development", "required_attributes": []},
            ]
            if use_cue:
                assert jq_path not in api["paths"]
                assert projection_doc in api["paths"]
                del api["paths"][projection_doc]
                assert request(jq, expected=501) == {"error": "jq filters are unavailable in CUE browse mode"}
                assert request(projection + "/schema-url") == schema_url
                assert request(projection + "/event-summary") == expected_summary
                assert request(projection + "/metric-inventory") == expected_inventory
                assert request(projection + "/metric-inventory", expected=405, method="POST") == b""
                assert request(projection + "/event-summary", expected=405, method="POST") == b""
                unknown = {"error": "Unknown CUE registry projection"}
                if caller_view is None:
                    unknown["name"] = ".schema_url"
                assert request(projection + "/.schema_url", expected=404) == unknown
                if caller_view is not None:
                    url = projection + "/stable-events"
                    receipts = []
                    payload = request(url, raw=True, receipt=receipts)
                    assert payload == b'[{"name":"app.completed","stability":"stable"}]'
                    view_id, digest = receipts[0]
                    assert view_id == "stable-events" and re.fullmatch(r"[a-f0-9]{64}", digest)
                    assert request(projection + "/schema-url", receipt=receipts) == schema_url
                    assert projection in api["paths"]
                    del api["paths"][projection]
                    catalog_receipts = []
                    expected_catalog = json.dumps(
                        sorted(["stable-events", *all_selectors]), separators=(",", ":")
                    ).encode()
                    assert request(projection, raw=True, receipt=catalog_receipts) == expected_catalog
                    for protected in (projection, url):
                        for encoded in refused_queries:
                            controls = []
                            assert request(protected + encoded, expected=400, receipt=controls) == refusal_body
                            assert controls == [(None, None)], (protected, encoded, controls)
                    assert request(projection, expected=405, method="POST", receipt=catalog_receipts) == b""
                    assert request(url, expected=405, method="POST", receipt=receipts) == b""
                    typed_payloads = {}
                    assert named_oracle is not None
                    for key, (_, _, expected_names) in all_selectors.items():
                        typed_url = projection + "/" + key
                        typed_receipts = []
                        body = request(typed_url, raw=True, receipt=typed_receipts)
                        assert body == named_oracle[key], (key, body, named_oracle[key])
                        projected = json.loads(body)
                        assert isinstance(projected, list) and len(projected) == len(expected_names)
                        identity_field = "name" if key in named_selectors else "type"
                        assert [row[identity_field] for row in projected] == expected_names
                        for encoded in refused_queries:
                            assert request(typed_url + encoded, expected=400, receipt=typed_receipts) == refusal_body
                        assert request(typed_url, expected=405, method="POST", receipt=typed_receipts) == b""
                        assert typed_receipts == [(key, digest)] + [(None, None)] * (len(refused_queries) + 1)
                        typed_payloads[key] = body
                    neighboring = filter_url(metric_query(*named_selectors["development-gauges"][:2]))
                    span_neighbor = filter_url(span_query(*named_span_selectors["development-internal-spans"][:2]))
                    entity_filter = filter_url(f'[{entity_query("stable")}] | sort_by(.type)')
                    for path in (neighboring, span_neighbor, entity_filter, jq_path):
                        assert request(path, expected=501) == {
                            "error": "jq filters are unavailable in CUE browse mode"}
                    for replacement in ("malformed after startup", restart_view_document):
                        caller_view.write_text(replacement)
                        assert request(projection, raw=True, receipt=catalog_receipts) == expected_catalog
                        for key, body in typed_payloads.items():
                            typed_receipts = []
                            assert request(projection + "/" + key, raw=True, receipt=typed_receipts) == body
                            assert typed_receipts == [(key, digest)]
                        assert request(url, raw=True, receipt=receipts) == payload
                        new_receipt = []
                        assert request(projection + "/" + restart_name, expected=404, receipt=new_receipt) == {
                            "error": "Unknown CUE registry projection"}
                        assert new_receipt == [(None, None)]
                    assert catalog_receipts == [(None, digest), (None, None), (None, digest), (None, digest)]
                    assert receipts == [(view_id, digest), (None, digest), (None, None),
                                        (view_id, digest), (view_id, digest)]
            elif disabled_build:
                assert jq_path not in api["paths"]
                assert projection_doc not in api["paths"]
                assert request(jq, expected=501) == {
                    "error": "jq filters are unavailable without legacy-jq support"
                }
            else:
                assert projection_doc not in api["paths"]
                del api["paths"][jq_path]
                assert request(jq) == schema_url
                query = urlencode({"filter": ".registry.events | map({name, stability}) | sort_by(.name)"})
                assert request(jq_path + "?" + query) == expected_summary
                query = urlencode({"filter": (
                    '.registry.metrics | map({name, instrument, unit, stability, '
                    'required_attributes: ((.attributes // []) | '
                    'map(select(.requirement_level == "required") | .key) | sort)}) | sort_by(.name)'
                )})
                assert request(jq_path + "?" + query) == expected_inventory
                if named_oracle is not None:
                    for name, (instrument, stability, expected_names) in named_selectors.items():
                        exact_query = f"[{metric_query(instrument, stability)}] | sort_by(.name)"
                        payload = request(filter_url(exact_query), raw=True)
                        rows = json.loads(payload)
                        assert isinstance(rows, list) and len(rows) == len(expected_names)
                        assert [row["name"] for row in rows] == expected_names
                        named_oracle[name] = payload
                    unbracketed = request(
                        filter_url(metric_query(*named_selectors["development-gauges"][:2])), raw=True)
                    assert isinstance(json.loads(unbracketed), dict)
                    assert named_oracle["development-gauges"] == b"[" + unbracketed + b"]"
                    for label, (kind, stability, expected_types) in named_span_selectors.items():
                        exact_query = f"[{span_query(kind, stability)}] | sort_by(.type)"
                        payload = request(filter_url(exact_query), raw=True)
                        rows = json.loads(payload)
                        assert isinstance(rows, list) and len(rows) == len(expected_types)
                        assert [row["type"] for row in rows] == expected_types
                        assert all(set(row) == {"kind", "stability", "type"} for row in rows)
                        named_oracle[label] = payload
                    single_span = request(
                        filter_url(span_query(*named_span_selectors["development-internal-spans"][:2])), raw=True)
                    assert isinstance(json.loads(single_span), dict)
                    assert named_oracle["development-internal-spans"] == b"[" + single_span + b"]"
                    for label, (_, stability, expected_types) in named_entity_selectors.items():
                        entity_filter = f'[{entity_query(stability)}] | sort_by(.type)'
                        payload = request(filter_url(entity_filter), raw=True)
                        rows = json.loads(payload)
                        assert isinstance(rows, list) and [row["type"] for row in rows] == expected_types
                        assert all(set(row) == {"identity_keys", "stability", "type"} for row in rows)
                        assert [row["identity_keys"] for row in rows] == [["app.region", "app.status"], ["app.status"]]
                        named_oracle[label] = payload
                    private = request(filter_url('[.registry.entities[] | .type]'))
                    assert "private.node" in private
                    identity = request(jq_path, raw=True)
                    assert request(filter_url("."), raw=True) == identity
                    assert json.loads(identity)["schema_url"] == schema_url
            schema = request("/api/v1/schema/MaterializedRegistryV2")
            assert schema["title"] == "ForgeResolvedRegistry"
            return (stats, attribute, event, page, filtered, api["paths"], schema)
        finally:
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait(timeout=3)


def semantic(value):
    if isinstance(value, tuple):
        return tuple(semantic(item) for item in value)
    if isinstance(value, list):
        return [semantic(item) for item in value]
    if not isinstance(value, dict):
        return value
    # The CUE registry does not claim authored YAML file paths.
    return {key: semantic(item) for key, item in value.items()
            if not (key == "provenance" and set(item) == {"path"})}


def refused(args, diagnostic, *, timeout=15):
    # ANSI diagnostics wrap depending on display width; inspect the same
    # unwrapped message while still requiring refusal before binding.
    result = subprocess.run([*args, "--diagnostic-format", "json"],
                            cwd=repo, capture_output=True, text=True, timeout=timeout)
    messages = []
    decoder = json.JSONDecoder()
    for stream in (result.stdout, result.stderr):
        # Progress lines can surround the JSON report. Parse complete arrays
        # and inspect diagnostic text, not its escaped or wrapped encoding.
        for start in re.finditer(r"^\[", stream, re.MULTILINE):
            try:
                report, _ = decoder.raw_decode(stream, start.start())
            except json.JSONDecodeError:
                continue
            if isinstance(report, list):
                for entry in report:
                    if isinstance(entry, dict) and isinstance(entry.get("diagnostic"), dict):
                        message = entry["diagnostic"].get("message")
                        if isinstance(message, str):
                            messages.append(message)
    assert result.returncode != 0 and any(diagnostic in message for message in messages), result
    assert all("HTTP server listening on" not in line
               for line in [result.stdout, result.stderr, *messages]), result


with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    cfg = root / "config.toml"
    cfg.write_text("", encoding="utf-8")
    source = root / "source"
    source.mkdir()
    (source / "manifest.yaml").write_text(
        f"file_format: definition_manifest/2.0\nschema_url: {schema_url}\nstability: stable\n",
        encoding="utf-8")
    (source / "model.yaml").write_bytes((fixture / "model.yaml").read_bytes())
    (source / "metrics.yaml").write_bytes((metrics / "metrics.yaml").read_bytes())
    (source / "spans.yaml").write_bytes((metrics / "spans.yaml").read_bytes())
    (source / "entities.yaml").write_bytes((metrics / "entities.yaml").read_bytes())
    publication = root / "publication.cue"
    publication.write_text(
        f'package registry\npublication: {{schema_url: "{schema_url}", stability: "stable"}}\n',
        encoding="utf-8")
    exemplar = args_for(stock, cfg, "--skip-policies", "-r", source)
    local = args_for(native, cfg, "--cue-file", fixture / "registry.cue", "--cue-file", metrics / "metrics.cue",
                     "--cue-file", metrics / "spans.cue", "--cue-file", metrics / "entities.cue",
                     "--cue-file", publication)
    named_oracle = {}
    expected = browse(root, exemplar, False, named_oracle=named_oracle)
    if sys.argv[2:] == ["--stock-only"]:
        print("Verified pinned stock jq projections, bracketed metric/span/entity arrays, and neighboring controls.")
        sys.exit(0)
    if sys.argv[2:] == ["--unconfigured-only"]:
        bare = {}
        for label, args, mode, no_jq in (
            ("legacy", args_for(native, cfg, "--skip-policies", "-r", source), False,
             os.environ.get("WEAVER_NO_JQ") == "1"),
            ("plain-cue", [*local, "--skip-policies"], True, False),
        ):
            surface = {}
            probe = browse(root, args, mode, disabled_build=no_jq, surface=surface)
            assert semantic(expected[:-1]) == semantic(probe[:-1])
            status, media_type, payload = surface["unconfigured_catalog"]
            bare[label] = {"openapi_sha256": hashlib.sha256(surface["openapi"]).hexdigest(),
                           "catalog_fallback": [status, media_type, hashlib.sha256(payload).hexdigest()]}
        print(json.dumps(bare, sort_keys=True))
        sys.exit(0)
    views = root / "views.cue"
    event_document = {'source': 'event-summary', 'stability': 'stable'}
    view_document = "package view\nviews: " + json.dumps({
        'stable-events': event_document,
        **{key: {'source': 'metric-inventory', 'instrument': instrument, 'stability': stability}
           for key, (instrument, stability, _) in named_selectors.items()},
        **{key: {'source': 'span-summary', 'kind': kind, 'stability': stability}
           for key, (kind, stability, _) in named_span_selectors.items()},
        **{key: {'source': source_kind, 'stability': stability}
           for key, (source_kind, stability, _) in named_entity_selectors.items()},
    }) + "\n"
    views.write_text(view_document)
    configured_surface = {}
    configured_args = [*local, "--skip-policies", "--cue-view-file", views]
    observed = browse(root, configured_args, True, caller_view=views, named_oracle=named_oracle,
                      surface=configured_surface)
    # The same view file that produced a frozen live catalog must be validated
    # afresh on cold start. A malformed replacement refuses before listen.
    views.write_text('package view\nviews: invalid: {source: "metric-inventory", stability: "stable"}\n')
    refused([*configured_args, "--bind", "127.0.0.1:0"], "could not evaluate CUE serve view")
    views.write_text(restart_view_document)
    browse(root, configured_args, True, restart=True)
    views.write_text(view_document)
    # The generated schema reflects current Rust types (including today's
    # deprecation vocabulary), not the historical stock JSON Schema.
    legacy_surface, plain_surface = {}, {}
    no_jq = os.environ.get("WEAVER_NO_JQ") == "1"
    baseline = browse(
        root, args_for(native, cfg, "--skip-policies", "-r", source), False,
        disabled_build=no_jq, surface=legacy_surface,
    )
    assert semantic(expected[:-1]) == semantic(observed[:-1])
    assert semantic(baseline) == semantic(observed)
    plain = browse(root, [*local, "--skip-policies"], True, surface=plain_surface)
    assert semantic(plain) == semantic(observed)
    plain_api, configured_api = (json.loads(surface["openapi"]) for surface in (plain_surface, configured_surface))
    assert configured_api["paths"].pop("/api/v1/registry/projection")["get"]["responses"]["200"]
    assert configured_api == plain_api
    # When a verified predecessor of this feature profile is available,
    # require *unconfigured* OpenAPI and SPA-fallback bytes to be identical.
    if prior := os.environ.get("WEAVER_SERVE_COMPAT_BASELINE"):
        prior_legacy, prior_plain = {}, {}
        browse(root, args_for(prior, cfg, "--skip-policies", "-r", source), False,
               disabled_build=no_jq, surface=prior_legacy)
        browse(root, [prior, *local[1:], "--skip-policies"], True, surface=prior_plain)
        assert legacy_surface == prior_legacy
        assert plain_surface == prior_plain
        print("Unconfigured HTTP surface and OpenAPI are byte-identical to the same-profile predecessor.")

    refused([*local, "--bind", "127.0.0.1:0"], "cannot enforce Weaver policies")
    refused([*local, "--skip-policies", "--bind", "0.0.0.0:0"], "requires a loopback bind")
    refused([*local, "--skip-policies", "--bind", "127.0.0.1:0", "--cors-origins", "*"],
            "same-origin access")
    refused([*local, "--skip-policies", "--bind", "127.0.0.1:0", "--policy", root / "legacy.rego"],
            "does not accept legacy registry policy options")
    refused([*local, "--skip-policies", "--bind", "127.0.0.1:0", "--include-unreferenced"],
            "does not accept legacy resolution options")

    view_inputs = [
        (root / "missing.cue", "No such file"),
        ("https://example.invalid/views.cue", "expected a local .cue serve view file"),
    ]
    invalid = root / "invalid-view.cue"
    invalid.write_text('package view\nviews: invalid: ' + json.dumps({**event_document, 'expression': '.'}))
    view_inputs.append((invalid, "field not allowed"))
    remote = root / "external-import.cue"
    remote.write_text('package view\nimport "example.invalid/views"\nviews: views.config\n')
    view_inputs.append((remote, "could not evaluate CUE serve view"))
    reserved = root / "reserved-view.cue"
    reserved.write_text(view_document.replace("stable-events", "event-summary"))
    view_inputs.append((reserved, "distinct from the built-in views"))
    oversized = root / "oversized-config.cue"
    oversized.write_text("//" + "x" * (32 * 1024))
    view_inputs.append((oversized, "of at most 32 KiB"))
    metric_view = {'source': 'metric-inventory', 'instrument': 'counter', 'stability': 'stable'}
    for label, view in {
        'missing-instrument': {'source': 'metric-inventory', 'stability': 'stable'},
        'invalid-instrument': {**metric_view, 'instrument': 'not-an-instrument'},
        'missing-stability': {'source': 'metric-inventory', 'instrument': 'counter'},
        'invalid-stability': {**metric_view, 'stability': 'not-a-stability'},
        'extra-field': {**metric_view, 'expression': '.'},
        'wrong-kind-field': {**event_document, 'instrument': 'counter'},
    }.items():
        invalid = root / (label + '.cue')
        invalid.write_text('package view\nviews: invalid: ' + json.dumps(view))
        view_inputs.append((invalid, 'could not evaluate CUE serve view'))
    for view, diagnostic in view_inputs:
        refused([*local, "--skip-policies", "--bind", "127.0.0.1:0", "--cue-view-file", view], diagnostic)
    refused(args_for(native, cfg, "--skip-policies", "-r", source, "--bind", "127.0.0.1:0",
                     "--cue-view-file", views), "requires CUE registry files")

    span_view = {'source': 'span-summary', 'kind': 'server', 'stability': 'stable'}
    for label, view in {
        'span-missing-kind': {'source': 'span-summary', 'stability': 'stable'},
        'span-invalid-kind': {**span_view, 'kind': 'not-a-span-kind'},
        'span-invalid-stability': {**span_view, 'stability': 'alpha'},
        'span-extra-expression': {**span_view, 'expression': '.'},
        'span-metric-field': {**span_view, 'instrument': 'counter'},
        'event-span-field': {**event_document, 'kind': 'server'},
    }.items():
        invalid = root / (label + '.cue')
        invalid.write_text('package view\nviews: invalid: ' + json.dumps(view))
        refused([*local, "--skip-policies", "--bind", "127.0.0.1:0", "--cue-view-file", invalid],
                'could not evaluate CUE serve view')
    too_many = root / "too-many-spans.cue"
    too_many.write_text(
        'package registry\nregistry: spans: {\n' + '\n'.join(
            f'"lab.span{i:02d}": {{kind:"server", name:{{note:"Generated."}}, stability:"stable", '
            f'brief:"Generated {i}.", attributes:{{}}}}'
            for i in range(51)) + '\n}\n')
    too_many_view = root / "too-many-view.cue"
    too_many_view.write_text('package view\nviews: "over-limit": ' + json.dumps(span_view) + '\n')
    refused([*local, "--skip-policies", "--bind", "127.0.0.1:0", "--cue-file", too_many,
             "--cue-view-file", too_many_view], 'list.MaxItems(50)')

    entity_view = {'source': 'entity-identity-summary', 'stability': 'stable'}
    for label, view in {
        'entity-missing-stability': {'source': 'entity-identity-summary'},
        'entity-invalid-stability': {**entity_view, 'stability': 'alpha'},
        'entity-cross-family-kind': {**entity_view, 'kind': 'server'},
        'entity-extra-expression': {**entity_view, 'expression': '.'},
        'entity-private-override': {**entity_view, 'include_private': True},
    }.items():
        invalid = root / (label + '.cue')
        invalid.write_text('package view\nviews: invalid: ' + json.dumps(view))
        refused([*local, "--skip-policies", "--bind", "127.0.0.1:0", "--cue-view-file", invalid],
                'could not evaluate CUE serve view')
    entity_overflow = root / "entity-overflow.cue"
    # Isolate the row cap from unrelated metrics, events, spans, and entities.
    entity_overflow.write_text(
        'package registry\npublication: {schema_url: "https://example.test/overflow/1.0.0", stability: "stable"}\n'
        'registry: { attributes: "lab.id": {type: "string", stability: "stable", brief: "ID.", examples: "x"}\n'
        'entities: {\n' + '\n'.join(
            f'"lab.entity{i:02d}": {{stability:"stable", brief:"Entity.", identity:["lab.id"]}}'
            for i in range(51)) + '\n}}\n')
    entity_overflow_view = root / "entity-overflow-view.cue"
    entity_overflow_view.write_text('package view\nviews: overflow: ' + json.dumps(entity_view) + '\n')
    overflow_args = args_for(native, cfg, "--cue-file", entity_overflow)
    # Real pinned CUE takes longer than 15s to validate an exact 51-row model.
    # Give only this boundary fixture more time; a timeout is still a failure.
    refused([*overflow_args, "--skip-policies", "--bind", "127.0.0.1:0",
             "--cue-view-file", entity_overflow_view],
            'list.MaxItems(50)): len(list) > MaxItems(50) (51 > 50)', timeout=45)

    policy = repo / "cue-native/testdata/package-policy"
    allowed_args = [*local, "--cue-view-file", views, "--cue-policy-file", policy / "policy.cue"]
    allowed = browse(root, allowed_args, True, caller_view=views, named_oracle=named_oracle)
    assert semantic(allowed) == semantic(observed)
    views.write_text(view_document)
    refused([*allowed_args, "--skip-policies", "--bind", "127.0.0.1:0"],
            'cannot combine a CUE policy with policy skipping')
    refused([*allowed_args, "--policy", root / "legacy.rego", "--bind", "127.0.0.1:0"],
            "CUE registry policies do not support Weaver's Rego policy paths")
    refused([*local, "--bind", "127.0.0.1:0", "--cue-policy-file", policy / "policy.cue",
             "--cue-file", policy / "registry.cue", "--cue-file", policy / "violations.cue"],
            "forbidden_required_metric_attribute")
    refused([*local, "--bind", "127.0.0.1:0", "--cue-view-file", views,
             "--cue-policy-file", policy / "policy.cue",
             "--cue-file", policy / "registry.cue", "--cue-file", policy / "violations.cue"],
            "forbidden_required_metric_attribute")

    dep = root / "dependency.cue"
    dep.write_text("""package registry
let provider = "https://provider.example/schemas/1.0.0"
registry: attribute_dependency: provider
dependencyInputs: attributeProvider: {
    schema_url: provider
    attributes: "provider.mode": {
        type: "string"
        brief: "Provider mode."
        stability: "stable"
        examples: "example"
    }
}
""", encoding="utf-8")
    refused([*local, "--skip-policies", "--bind", "127.0.0.1:0", "--cue-file", dep],
            "registries without dependencies")
    print("Verified stock/CUE HTTP browse, typed stats, fixed projections, jq refusal and startup guards.")
    print("Verified frozen caller-defined event and 0/1/2 metric and span CUE arrays against exact stock HTTP, "
          "public entity identity-key parity, raw query/receipt fencing, opt-in name discovery, and live-versus-cold startup readback.")
