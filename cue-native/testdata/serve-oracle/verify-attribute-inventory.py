#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Qualify configured attribute keys against pinned stock and candidate HTTP."""
import argparse
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import re
import socket
import subprocess
import tempfile
import time
from urllib.error import HTTPError, URLError
from urllib.parse import urlencode
from urllib.request import ProxyHandler, Request, build_opener

STOCK_SHA = "480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba"
PREDECESSOR_CUE_SHA = "b1e73b13d87ed1812de7626108324600f478b9b862bc926f9a360ffd01d19297"
CUE_SHA = "602b58e9e6573f5b0523dd7584027341ce70c6d397b75cb8b50913f4c008e296"
URL = "https://example.test/attribute-inventory/1.0.0"
CATALOG = "/api/v1/registry/projection"
FILTER = "/api/v1/registry/filter"
SELECTORS = {
    "app-stable": ("app", "stable", ["app.region", "app.status"]),
    "app-development": ("app", "development", ["app.queue"]),
    "empty-stable": ("other", "stable", []),
}
OPENER = build_opener(ProxyHandler({}))


def sha(path):
    with path.open("rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


def encode(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":")).encode()


@contextmanager
def serving(root, args, env, native):
    if native:
        addr = "127.0.0.1:0"
    else:
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            addr = f"127.0.0.1:{sock.getsockname()[1]}"
    log = root / "http.log"
    with log.open("wb") as file:
        process = subprocess.Popen([*args, "--bind", addr], cwd=root, env=env,
                                   stdout=file, stderr=subprocess.STDOUT)
        try:
            def request(path, method="GET"):
                try:
                    response = OPENER.open(Request(f"http://{addr}{path}", method=method), timeout=2)
                except HTTPError as error:
                    response = error
                with response:
                    return (response.status, response.headers.get("Content-Type"),
                            response.headers.get("Weaver-View-Id"),
                            response.headers.get("Weaver-Browse-Snapshot-Sha256"), response.read())
            deadline = time.monotonic() + 30
            while True:
                text = log.read_text(errors="replace")
                if native:
                    if found := re.search(r"HTTP server listening on (127\.0\.0\.1:[0-9]+)", text):
                        addr = found[1]
                try:
                    if not addr.endswith(":0") and request("/health")[0] == 200:
                        break
                except URLError:
                    pass
                assert process.poll() is None and time.monotonic() < deadline, text
                time.sleep(.05)
            yield request
        finally:
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=5)


def query(namespace, stability):
    return ('.registry.attributes[] | select(.stability == "' + stability
            + '" and (.key | startswith("' + namespace + '.")) and '
            '.annotations.dependency_resolution.exclude != true) | {key, stability}')


def select(expr):
    return FILTER + "?" + urlencode({"filter": expr})


def refuse(root, args, env, diagnostic, *, timeout=45):
    result = subprocess.run([*args, "--bind", "127.0.0.1:0", "--diagnostic-format", "json"],
                            cwd=root, env=env, capture_output=True, text=True, timeout=timeout)
    decoder = json.JSONDecoder()
    messages = []
    for stream in (result.stdout, result.stderr):
        for start in re.finditer(r"^\[", stream, re.MULTILINE):
            try:
                entries, _ = decoder.raw_decode(stream, start.start())
            except json.JSONDecodeError:
                continue
            if isinstance(entries, list):
                messages.extend(item["diagnostic"]["message"] for item in entries
                                if isinstance(item, dict) and isinstance(item.get("diagnostic"), dict)
                                and isinstance(item["diagnostic"].get("message"), str))
    assert result.returncode and any(diagnostic in msg for msg in messages), result
    assert "HTTP server listening on" not in result.stdout + result.stderr + "".join(messages), result


def predecessor_cue_path(parser, opts, current):
    if opts.candidate and (current.name != "cue" or not os.access(current, os.X_OK)):
        parser.error("compiled qualification requires the pinned current executable named cue")
    if opts.same_role_predecessor_cue is None:
        return None
    if not (opts.candidate and opts.same_role_predecessor):
        parser.error("a predecessor CUE pin requires both compiled roles")
    try:
        old_cue = opts.same_role_predecessor_cue.resolve(strict=True)
        if not old_cue.is_file() or not os.access(old_cue, os.X_OK) or sha(old_cue) != PREDECESSOR_CUE_SHA:
            parser.error("predecessor CUE must be the pinned v0.17.1 executable")
    except OSError:
        parser.error("predecessor CUE must be the pinned v0.17.1 executable")
    return old_cue


def predecessor_surface_env(root, env, old_cue):
    if old_cue is None:
        return env
    old_tools = root / "predecessor-tools"
    old_tools.mkdir()
    (old_tools / "cue").symlink_to(old_cue)
    return {**env, "PATH": str(old_tools) + ":/usr/bin:/bin"}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("stock", type=Path)
    parser.add_argument("cue", type=Path)
    parser.add_argument("--candidate", type=Path)
    parser.add_argument("--same-role-predecessor", type=Path)
    parser.add_argument("--same-role-predecessor-cue", type=Path)
    opts = parser.parse_args()
    if bool(opts.candidate) != bool(opts.same_role_predecessor):
        parser.error("candidate requires a same-role predecessor, and vice versa")
    repo = Path(__file__).resolve().parents[3]
    c = repo / "cue-native"
    stock, cue = opts.stock.absolute(), opts.cue.absolute()
    assert sha(stock) == STOCK_SHA and sha(cue) == CUE_SHA
    predecessor_cue = predecessor_cue_path(parser, opts, cue)
    candidate = opts.candidate.absolute() if opts.candidate else None
    parent = opts.same_role_predecessor.absolute() if opts.same_role_predecessor else None
    if candidate:
        assert sha(candidate) != sha(parent)
    with tempfile.TemporaryDirectory(prefix="weaver-attribute-inventory-") as tmp:
        root = Path(tmp)
        src = root / "source"
        src.mkdir()
        cfg = root / "weaver.toml"
        cfg.touch()
        (src / "manifest.yaml").write_text(
            f"file_format: definition_manifest/2.0\nschema_url: {URL}\nstability: stable\n")
        env = {"PATH": str(cue.parent) + ":/usr/bin:/bin", "HOME": str(root), "CUE_REGISTRY": "none",
               "CUE_CACHE_DIR": str(root / "cache"), "NO_COLOR": "1", "GOMAXPROCS": "2",
               "RAYON_NUM_THREADS": "2"}
        fields = {"type": "string", "brief": "Fixture attribute.", "examples": "example"}
        attrs = {k: {**fields, "stability": s} for k, s in (
            ("app.region", "stable"), ("app.status", "stable"), ("app.queue", "development"),
            ("application.status", "stable"), ("app", "stable"), ("app.secret", "stable"))}
        attrs["app.secret"]["annotations"] = {"dependency_resolution": {"exclude": True}}
        attrs["app.status"]["annotations"] = {"dependency_resolution": {"exclude": False}}
        (src / "attrs.yaml").write_bytes(encode({
            "file_format": "definition/2",
            "attributes": [{"key": k, **v} for k, v in attrs.items()],
        }))
        model = root / "registry.cue"
        model.write_bytes(b"package registry\nregistry: attributes: " + encode(attrs))
        publication = root / "publication.cue"
        publication.write_bytes(b"package registry\npublication: " + encode({
            "schema_url": URL, "stability": "stable",
        }))
        def serve(exe, *args):
            return [exe, "--config", cfg, "serve", "--skip-policies", *args]
        data = {}
        with serving(root, serve(stock, "-r", src), env, False) as http:
            for name, (namespace, stability, keys) in SELECTORS.items():
                jq = query(namespace, stability)
                stock_body = http(select(f"[{jq}] | sort_by(.key)"))
                body = encode([{"key": key, "stability": stability} for key in keys])
                assert stock_body == (200, "application/json", None, None, body), stock_body
                data[name] = body
                if len(keys) == 1:
                    assert http(select(jq))[4] == body[1:-1]
            bare = json.loads(http(select(".registry.attributes"))[4])
            assert {"app", "app.secret", "application.status"} <= {row["key"] for row in bare}
        views = root / "views.cue"
        specs = {view: dict(source="attribute-key-inventory", namespace=namespace, stability=stability)
                 for view, (namespace, stability, _) in SELECTORS.items()}
        def configure(value):
            views.write_bytes(b"package view\nviews: " + encode(value))
        def staged():
            return subprocess.run([cue, "export", "--out", "json", c / "serve-caller-view-config.cue", views],
                                  cwd=root, env=env, capture_output=True, timeout=15)
        configure(specs)
        qualified = staged()
        assert qualified.returncode == 0 and json.loads(qualified.stdout) == {"views": specs}, qualified
        lowered = root / "lowered.cue"
        lowered.write_text("package registry\n_serveCallerViews: close({\n" + "\n".join(
            json.dumps(k) + ": close(" + encode(v).decode() + ")" for k, v in specs.items()) + "\n})\n")
        def evaluate(expr, *extra):
            return subprocess.run([cue, "export", "--out", "json", "-e", expr,
                c / "registry.cue", c / "package.cue", c / "serve-browse.cue",
                c / "serve-caller-views.cue", model, publication, lowered, *extra],
                cwd=root, env=env, capture_output=True, timeout=45)
        answers = evaluate("serveCallerViewResults")
        assert answers.returncode == 0 and not answers.stderr, answers
        assert {k: encode(v) for k, v in json.loads(answers.stdout).items()} == data
        print("Pinned stock HTTP and CUE bytes agree for local attribute inventories: 0, 1, 2 rows.")
        width = root / "overflow.cue"
        def overflow(extras):
            width.write_bytes(b"package registry\nregistry: attributes: " + encode({
                f"app.extra_{i:02d}": {**fields, "stability": "stable"} for i in range(extras)
            }))
        overflow(48)
        limit = evaluate("serveCallerViewResults", width)
        assert limit.returncode == 0 and len(json.loads(limit.stdout)["app-stable"]) == 50, limit
        overflow(49)
        bounded = evaluate("serveCallerViewResults", width)
        assert bounded.returncode and b"list.MaxItems(50)" in bounded.stderr and b"(51 > 50)" in bounded.stderr
        assert not bounded.stdout
        exemplar = specs["app-stable"]
        malformed = [
            {k: v for k, v in exemplar.items() if k != "namespace"},
            {**exemplar, "namespace": "app.*"},
            {**exemplar, "namespace": "a" * 33},
            {**exemplar, "stability": "alpha"},
            {**exemplar, "expression": ".registry"},
            {**exemplar, "include_private": True},
        ]
        for bad in malformed:
            configure({"invalid": bad})
            rejected = staged()
            assert rejected.returncode and not rejected.stdout, rejected
        print("Six malformed selectors refused; CUE admitted 50 rows and refused 51.")
        if not candidate:
            return
        def local(exe, *args):
            return serve(exe, "--cue-file", model, "--cue-file", publication, *args)
        prior_env = predecessor_surface_env(root, env, predecessor_cue)
        for mode in ("legacy", "plain-cue"):
            def args(exe):
                return serve(exe, "-r", src) if mode == "legacy" else local(exe)
            def surface(exe, surface_env):
                with serving(root, args(exe), surface_env, mode == "plain-cue") as http:
                    api, fallback = http("/api/v1/openapi.json"), http(CATALOG)
                    assert api[0] == 200 and CATALOG not in json.loads(api[4])["paths"]
                    assert fallback[0] in (200, 404) and not fallback[1].startswith("application/json")
                    return api, fallback
            assert surface(parent, prior_env) == surface(candidate, env), mode
        configure(specs)
        native = local(candidate, "--cue-view-file", views)
        with serving(root, native, env, True) as http:
            catalog = http(CATALOG)
            digest = catalog[3]
            assert re.fullmatch(r"[a-f0-9]{64}", digest)
            assert catalog == (200, "application/json", None, digest, encode(sorted(specs)))
            for name, body in data.items():
                path = CATALOG + "/" + name
                assert http(path) == (200, "application/json", name, digest, body)
                for suffix in ("?filter=.", "?filter=.&filter=%2E", "?%66ilter=%2E", "?context=*", "?filter"):
                    assert http(path + suffix)[:4] == (400, "application/json", None, None)
                post = http(path, method="POST")
                assert post[0] == 405 and post[2:] == (None, None, b"")
            assert http(select(f"[{query('app', 'stable')}]"))[:4] == (501, "application/json", None, None)
            configure({"invalid": malformed[1]})
            assert http(CATALOG) == catalog
            for name, body in data.items():
                assert http(CATALOG + "/" + name) == (200, "application/json", name, digest, body)
        refuse(root, native, env, "could not evaluate CUE serve view")
        configure(specs)
        refuse(root, [*native, "--cue-file", width], env, "(51 > 50)")
        print("Same-role HTTP surface preserved and configured views froze, rejected query/POST, and failed closed before bind.")


if __name__ == "__main__":
    main()
